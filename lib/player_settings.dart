import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';

/// Player options. PlayerActivity.kt reads the same keys.
class PlayerSettings extends StatefulWidget {
  const PlayerSettings({super.key});
  @override
  State<PlayerSettings> createState() => _PlayerSettingsState();
}

class _PlayerSettingsState extends State<PlayerSettings> {
  static const aspects = {
    '0': 'Original / Fit', '1': 'Stretch', '2': 'Crop to fill',
    '3': '1:1', '4': '4:3', '5': '16:9', '6': '21:9',
  };
  static const qualities = {
    '': 'Highest available', '1080': 'Up to 1080p', '720': 'Up to 720p',
    '480': 'Up to 480p', '360': 'Up to 360p',
  };
  final agent = TextEditingController();
  final referer = TextEditingController();
  String aspect = '0', quality = '';
  bool background = false, boost = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final a = await getPref('aspect');
    final q = await getPref('quality');
    final b = await getPref('background');
    final u = await getPref('userAgent');
    final r = await getPref('referer');
    final v = await getPref('boost');
    if (!mounted) return;
    setState(() {
      aspect = aspects.containsKey(a) ? a! : '0';
      quality = qualities.containsKey(q) ? q! : '';
      background = b == '1';
      boost = v == '1';
      agent.text = u ?? '';
      referer.text = r ?? '';
    });
  }

  @override
  void dispose() {
    agent.dispose();
    referer.dispose();
    super.dispose();
  }

  Widget _pick(String label, Map<String, String> items, String value,
          ValueChanged<String> changed) =>
      Row(children: [
        Expanded(child: Text(label)),
        DropdownButton<String>(
          value: value,
          underline: const SizedBox(),
          items: [
            for (final e in items.entries)
              DropdownMenuItem(value: e.key, child: Text(e.value)),
          ],
          onChanged: (v) {
            if (v != null) changed(v);
          },
        ),
      ]);

  Widget _field(String key, String label, TextEditingController c) => TextField(
        controller: c,
        autocorrect: false,
        decoration: InputDecoration(labelText: label),
        onChanged: (v) => setPref(key, v.trim()),
      );

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(children: [
          _pick('Default aspect', aspects, aspect, (v) {
            setState(() => aspect = v);
            setPref('aspect', v);
          }),
          _pick('Preferred quality', qualities, quality, (v) {
            setState(() => quality = v);
            setPref('quality', v);
          }),
          _field('userAgent', 'Stream User-Agent', agent),
          _field('referer', 'Stream Referer (optional)', referer),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Keep playing when the screen is off'),
            value: background,
            onChanged: (v) {
              setState(() => background = v);
              setPref('background', v ? '1' : '');
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Volume boost above 100%'),
            subtitle: const Text('বেশি জোরে শব্দ ফাটতে পারে ও কানের ক্ষতি হতে পারে।'),
            value: boost,
            onChanged: (v) {
              setState(() => boost = v);
              setPref('boost', v ? '1' : '');
            },
          ),
        ]),
      );
}
