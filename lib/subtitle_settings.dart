import 'package:flutter/material.dart';
import 'bridge.dart';
import 'subtitle_preview.dart';

/// PlayerActivity.kt reads the same keys.
class SubtitleSettings extends StatefulWidget {
  const SubtitleSettings({super.key});
  @override
  State<SubtitleSettings> createState() => _SubtitleState();
}

class _SubtitleState extends State<SubtitleSettings> {
  static const options = {
    'subFont': ('Font family', {'0': 'Default', '1': 'Sans-serif', '2': 'Serif', '3': 'Monospace'}, '0'),
    'subSize': ('Font size', {'0.5': '50%', '0.75': '75%', '1': '100%', '1.5': '150%', '2': '200%'}, '1'),
    'subColor': ('Font color', {'#FFFFFF': 'White', '#FFFF00': 'Yellow', '#00FF00': 'Green', '#00FFFF': 'Cyan'}, '#FFFFFF'),
    'subBg': ('Background opacity', {'0': '0%', '64': '25%', '128': '50%', '191': '75%', '255': '100%'}, '0'),
    'subEdge': ('Edge style', {'0': 'None', '1': 'Outline', '2': 'Shadow'}, '2'),
    'subAlpha': ('Font opacity', {'64': '25%', '128': '50%', '191': '75%', '255': '100%'}, '255'),
    'subWin': ('Window color', {'#000000': 'Black', '#FFFFFF': 'White', '#FFFF00': 'Yellow', '#00FF00': 'Green', '#00FFFF': 'Cyan'}, '#000000'),
    'subWinA': ('Window opacity', {'0': '0%', '64': '25%', '128': '50%', '191': '75%', '255': '100%'}, '0'),
  };
  final values = <String, String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final keys = options.keys.toList();
    final vals = await Future.wait([for (final k in keys) getPref(k)]);
    for (var i = 0; i < keys.length; i++) {
      final e = options[keys[i]]!;
      // Do not overwrite a chip the user already tapped during load.
      values.putIfAbsent(
          keys[i], () => e.$2.containsKey(vals[i]) ? vals[i]! : e.$3);
    }
    if (mounted) setState(() {});
  }

  String _value(String key) => values[key] ?? options[key]!.$3;

  Color _hex(String v) => Color(int.parse('FF${v.substring(1)}', radix: 16));

  /// Close to how the player draws it; the exact look depends on the phone.
  Widget _preview() {
    final ink = _hex(_value('subColor'))
        .withValues(alpha: int.parse(_value('subAlpha')) / 255);
    final window = _hex(_value('subWin'))
        .withValues(alpha: int.parse(_value('subWinA')) / 255);
    final edge = _value('subEdge');
    return Container(
      width: double.infinity,
      height: 180,
      alignment: Alignment.bottomCenter,
      padding: const EdgeInsets.all(10),
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        image: DecorationImage(
            fit: BoxFit.cover,
            image: MemoryImage(Theme.of(context).brightness == Brightness.dark
                ? darkPreview
                : lightPreview)),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Container(
          padding: const EdgeInsets.all(8),
          color: window,
          child: ColoredBox(
          color: Colors.black.withValues(alpha: int.parse(_value('subBg')) / 255),
          child: Text('Subtitles will look like this',
              style: TextStyle(
                color: ink,
                fontSize: 15 * double.parse(_value('subSize')),
                fontFamily: const {
                  '1': 'sans-serif',
                  '2': 'serif',
                  '3': 'monospace'
                }[_value('subFont')],
                shadows: edge == '0'
                    ? null
                    : [
                        for (final o in edge == '1'
                            ? const [Offset(1, 1), Offset(-1, -1), Offset(1, -1), Offset(-1, 1)]
                            : const [Offset(2, 2)])
                          Shadow(color: Colors.black, offset: o)
                      ],
              )),
        ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(padding: EdgeInsets.zero, 
        child: Column(children: [
          _preview(),
          for (final e in options.entries) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                  padding: const EdgeInsets.only(top: 10, bottom: 4),
                  child: Text(e.value.$1)),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final o in e.value.$2.entries)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(o.value),
                        selected: (values[e.key] ?? e.value.$3) == o.key,
                        onSelected: (_) {
                          setState(() => values[e.key] = o.key);
                          setPref(e.key, o.key);
                        },
                      ),
                    ),
                ]),
              ),
            ),
          ],
          TextButton(
              onPressed: () {
                for (final e in options.entries) {
                  values[e.key] = e.value.$3;
                  setPref(e.key, e.value.$3);
                }
                setState(() {});
              },
              child: const Text('Reset subtitle style')),
        ]),
      );
}
