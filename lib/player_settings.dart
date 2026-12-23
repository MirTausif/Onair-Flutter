import 'dart:async';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';
import 'i18n.dart' show tr;

/// Player options. PlayerActivity.kt reads the same keys.
class PlayerSettings extends StatefulWidget {
  const PlayerSettings({super.key});
  @override
  State<PlayerSettings> createState() => _PlayerSettingsState();
}

class _PlayerSettingsState extends State<PlayerSettings> {
  // Order/labels are the old app's 10. Values keep PlayerActivity.kt's
  // meaning (1 Stretch, 2 Fill, 7 Smart, 8 Crop); 9 Auto is new and the
  // player treats an unknown index as Fit until it learns Auto.
  static const aspects = {
    '0': 'Original / Fit', '9': 'Auto', '3': '1:1', '4': '4:3',
    '5': '16:9', '6': '21:9', '2': 'Fill (crop to fill)',
    '8': 'Crop (zoomed)', '1': 'Stretch',
    '7': 'Smart stretch (cut black borders)',
  };
  // '' = Highest (legacy, no cap); 'auto' = adaptive (player parses no
  // number, so also no cap, but the choice itself is remembered).
  static const qualities = {
    'auto': 'Auto', '': 'Highest available', '2160': '2160p 4K',
    '1440': '1440p QHD', '1080': '1080p Full HD', '720': '720p HD',
    '576': '576p', '480': '480p', '360': '360p', '240': '240p',
    '144': '144p',
  };
  final agent = TextEditingController();
  final referer = TextEditingController();
  String aspect = '1', quality = ''; // old default: Stretch
  bool background = false, boost = false, pip = true;
  final _dirty = <String>{}; // keys touched before _load finished
  final _waits = <String, Timer>{};
  final _pending = <String, String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final vals = await Future.wait([
      getPref('aspect'), getPref('quality'), getPref('background'),
      getPref('userAgent'), getPref('referer'), getPref('boost'),
      getPref('pip'),
    ]);
    final a = vals[0], q = vals[1], b = vals[2], u = vals[3];
    final r = vals[4], v = vals[5], pipPref = vals[6];
    // A late load must not overwrite a choice/typing already made,
    // but discarding the whole load left every untouched control
    // showing defaults instead of its saved value. Merge per key.
    if (!mounted) return;
    setState(() {
      if (!_dirty.contains('aspect')) {
        aspect = aspects.containsKey(a) ? a! : '1';
      }
      if (!_dirty.contains('quality')) {
        quality = qualities.containsKey(q) ? q! : '';
      }
      if (!_dirty.contains('background')) background = b == '1';
      if (!_dirty.contains('boost')) boost = v == '1';
      if (!_dirty.contains('pip')) pip = pipPref != '0';
      if (!_dirty.contains('userAgent')) {
        agent.text = (u ?? '').length > 512 ? u!.substring(0, 512) : (u ?? '');
      }
      if (!_dirty.contains('referer')) {
        referer.text =
            (r ?? '').length > 4096 ? r!.substring(0, 4096) : (r ?? '');
      }
    });
  }

  @override
  void dispose() {
    // Flush a pending debounced save instead of losing the last edit.
    for (final e in _waits.entries) {
      e.value.cancel();
      final v = _pending[e.key];
      if (v != null) setPref(e.key, v);
    }
    agent.dispose();
    referer.dispose();
    super.dispose();
  }

  Widget _pick(String label, Map<String, String> items, String value,
          ValueChanged<String> changed) =>
      Row(children: [
        Expanded(child: Text(label)),
        Pick<String>(title: label, value: value, items: items, onChanged: changed),
      ]);

  Widget _field(String key, String label, TextEditingController c,
          {String? helper}) =>
      TextField(
        controller: c,
        autocorrect: false,
        decoration: InputDecoration(labelText: label, helperText: helper, hintText: key == 'userAgent' ? tr('Chrome Android (default)') : 'https://…'),
        onChanged: (v) {
          _dirty.add(key);
          // A referer with spaces/CRLF or no real host would be sent
          // as a broken/leaking header to every stream; store only
          // a valid web URL (empty while typing an invalid one).
          // User-Agent: strip control chars (header injection).
          String value = v.replaceAll(RegExp(r'[\r\n\x00-\x1f\x7f]'), ' ').trim();
          // A pasted megabyte was stored whole as a pref and
          // reloaded into the field on every settings open.
          final int cap = key == 'referer' ? 4096 : 512;
          if (value.length > cap) value = value.substring(0, cap);
          if (key == 'referer' && value.isNotEmpty) {
            final Uri? uri = Uri.tryParse(value);
            final bool ok = uri != null &&
                (uri.scheme == 'http' || uri.scheme == 'https') &&
                uri.host.isNotEmpty &&
                !value.contains(' ');
            if (!ok) value = '';
          }
          _pending[key] = value;
          _waits[key]?.cancel();
          _waits[key] = Timer(const Duration(milliseconds: 400), () {
            _pending.remove(key);
            setPref(key, value);
          });
        },
      );

  @override
  Widget build(BuildContext context) => Padding(padding: EdgeInsets.zero, 
        child: Column(children: [
          _pick('Default aspect', aspects, aspect, (v) {
            _dirty.add('aspect');
            setState(() => aspect = v);
            setPref('aspect', v);
          }),
          _field('userAgent', 'Stream User-Agent', agent),
          _field('referer', 'Stream Referer (optional)', referer,
              helper:
                  tr('Leave empty. If set, this address is sent to every stream server.')),
          _pick('Preferred quality', qualities, quality, (v) {
            _dirty.add('quality');
            setState(() => quality = v);
            setPref('quality', v);
          }),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Keep playing when the screen is off'),
            value: background,
            onChanged: (v) {
              _dirty.add('background');
              setState(() => background = v);
              setPref('background', v ? '1' : '');
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Allow volume boost above 100%'),
            // Old-app warning: loudness enhancer, distortion/hearing.
            subtitle: Text(tr('Too loud can distort the sound and damage your hearing.')),
            value: boost,
            onChanged: (v) {
              _dirty.add('boost');
              setState(() => boost = v);
              setPref('boost', v ? '1' : '');
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Picture-in-picture on Home'),
            value: pip,
            onChanged: (v) {
              _dirty.add('pip');
              setState(() => pip = v);
              setPref('pip', v ? '1' : '0');
            },
          ),
        ]),
      );
}
