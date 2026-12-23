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
  // Old app's full lists. Legacy values keep their meaning in
  // PlayerActivity.kt (font 1/2/3, edge 0 None/1 Outline/2 shadow);
  // new font 4/5/6 and edge 3/4 fall back there until it learns them.
  static const _colors = {
    '#FFFFFF': 'White', '#FFFF00': 'Yellow', '#00FF00': 'Green',
    '#00FFFF': 'Cyan', '#0000FF': 'Blue', '#FF00FF': 'Magenta',
    '#FF0000': 'Red', '#000000': 'Black',
  };
  static const _opacity = {
    '0': '0%', '64': '25%', '128': '50%', '191': '75%', '255': '100%'
  };
  static const options = {
    'subFont': ('Font family', {'0': 'Default', '1': 'Sans-serif', '2': 'Serif', '3': 'Monospace', '4': 'Casual', '5': 'Cursive', '6': 'Small caps'}, '0'),
    'subSize': ('Font size', {'0.5': '50%', '0.75': '75%', '1': '100%', '1.25': '125%', '1.5': '150%', '2': '200%', '2.5': '250%', '3': '300%', '3.5': '350%', '4': '400%'}, '1'),
    'subColor': ('Font color', _colors, '#FFFFFF'),
    'subAlpha': ('Font opacity', {'64': '25%', '128': '50%', '191': '75%', '255': '100%'}, '255'),
    'subEdge': ('Edge style', {'0': 'None', '2': 'Drop shadow', '3': 'Raised', '4': 'Depressed', '1': 'Outline'}, '2'),
    'subBgColor': ('Background color', _colors, '#000000'),
    'subBg': ('Background opacity', _opacity, '0'),
    'subWin': ('Window color', _colors, '#000000'),
    'subWinA': ('Window opacity', _opacity, '0'),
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
          color: _hex(_value('subBgColor')).withValues(alpha: int.parse(_value('subBg')) / 255),
          child: Text(_value('subFont') == '6' ? 'SUBTITLES WILL LOOK LIKE THIS' : 'Subtitles will look like this',
              style: TextStyle(
                color: ink,
                fontSize: 15 * double.parse(_value('subSize')),
                fontFamily: const {
                  '1': 'sans-serif',
                  '2': 'serif',
                  '3': 'monospace',
                  '4': 'casual',
                  '5': 'cursive',
                  '6': 'sans-serif',
                }[_value('subFont')],
                letterSpacing: _value('subFont') == '6' ? 1.2 : null,
                shadows: edge == '0'
                    ? null
                    : [
                        for (final o in switch (edge) {
                          '1' => const [Offset(1, 1), Offset(-1, -1), Offset(1, -1), Offset(-1, 1)],
                          '3' => const [Offset(-1, -1)],
                          '4' => const [Offset(1, 1)],
                          _ => const [Offset(2, 2)],
                        })
                          Shadow(
                              color: edge == '3'
                                  ? Colors.white70
                                  : Colors.black,
                              offset: o)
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
