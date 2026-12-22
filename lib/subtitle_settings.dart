import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';

/// PlayerActivity.kt reads the same keys.
class SubtitleSettings extends StatefulWidget {
  const SubtitleSettings({super.key});
  @override
  State<SubtitleSettings> createState() => _SubtitleState();
}

class _SubtitleState extends State<SubtitleSettings> {
  static const options = {
    'subSize': ('Font size', {'0.5': '50%', '0.75': '75%', '1': '100%', '1.5': '150%', '2': '200%'}, '1'),
    'subColor': ('Font color', {'#FFFFFF': 'White', '#FFFF00': 'Yellow', '#00FF00': 'Green', '#00FFFF': 'Cyan'}, '#FFFFFF'),
    'subBg': ('Background opacity', {'0': '0%', '64': '25%', '128': '50%', '191': '75%', '255': '100%'}, '0'),
    'subEdge': ('Edge style', {'0': 'None', '1': 'Outline', '2': 'Shadow'}, '2'),
  };
  final values = <String, String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    for (final e in options.entries) {
      final v = await getPref(e.key);
      values[e.key] = e.value.$2.containsKey(v) ? v! : e.value.$3;
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => Glass(
        child: Column(children: [
          for (final e in options.entries)
            Row(children: [
              Expanded(child: Text(e.value.$1)),
              DropdownButton<String>(
                value: values[e.key] ?? e.value.$3,
                underline: const SizedBox(),
                items: [
                  for (final o in e.value.$2.entries)
                    DropdownMenuItem(value: o.key, child: Text(o.value))
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => values[e.key] = v);
                  setPref(e.key, v);
                },
              ),
            ]),
        ]),
      );
}
