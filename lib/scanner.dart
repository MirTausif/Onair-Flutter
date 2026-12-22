import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';

/// url -> working. Unchecked channels are not in the map.
final scanStatus = ValueNotifier<Map<String, bool>>({});
final hideDead = ValueNotifier<bool>(false);
final scanProgress = ValueNotifier<String?>(null); // null = idle
bool _stop = false;

Future<void> loadScan() async {
  try {
    final s = await getPref('scan');
    if (s != null && s.isNotEmpty) {
      scanStatus.value = Map<String, bool>.from(jsonDecode(s) as Map);
    }
    hideDead.value = await getPref('hideDead') == '1';
  } catch (_) {}
}

Future<bool> _alive(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('user-agent',
        'Mozilla/5.0 (Linux; Android 13) Chrome/120 Mobile Safari/537.36');
    final res = await req.close().timeout(const Duration(seconds: 8));
    await res.listen((_) {}).cancel(); // headers are enough
    return res.statusCode < 400;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// Checks unchecked channels first; starts over when all are done.
Future<void> scan(int count) async {
  if (scanProgress.value != null) return;
  _stop = false;
  scanProgress.value = '0';
  try {
    final web = [
      for (final c in library.value?.channels ?? <Channel>[])
        if (c.url.startsWith('http')) c.url
    ];
    var todo = web.where((u) => !scanStatus.value.containsKey(u)).toList();
    if (todo.isEmpty) todo = web;
    todo = todo.take(count).toList();
    for (var i = 0; i < todo.length && !_stop; i += 5) {
      final part = todo.skip(i).take(5).toList();
      final ok = await Future.wait(part.map(_alive));
      scanStatus.value = {
        ...scanStatus.value,
        for (var j = 0; j < part.length; j++) part[j]: ok[j]
      };
      scanProgress.value = '${i + part.length}/${todo.length}';
    }
    await setPref('scan', jsonEncode(scanStatus.value));
  } finally {
    scanProgress.value = null;
  }
}

class ScannerSettings extends StatefulWidget {
  const ScannerSettings({super.key});
  @override
  State<ScannerSettings> createState() => _ScannerState();
}

class _ScannerState extends State<ScannerSettings> {
  int count = 100;

  void _dead() {
    final names = [
      for (final c in library.value?.channels ?? <Channel>[])
        if (scanStatus.value[c.url] == false) c.name
    ];
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => ListView.builder(
        itemCount: names.length,
        itemBuilder: (_, i) => ListTile(title: Text(names[i])),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Glass(
        child: ListenableBuilder(
          listenable: Listenable.merge([scanStatus, scanProgress, hideDead]),
          builder: (context, _) {
            final dead = scanStatus.value.values.where((v) => !v).length;
            final running = scanProgress.value != null;
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Expanded(child: Text('Channels per round')),
                DropdownButton<int>(
                  value: count,
                  items: [
                    for (final n in [100, 200, 500])
                      DropdownMenuItem(value: n, child: Text('$n'))
                  ],
                  onChanged: (v) => setState(() => count = v ?? 100),
                ),
              ]),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show only working channels'),
                value: hideDead.value,
                onChanged: (v) {
                  hideDead.value = v;
                  setPref('hideDead', v ? '1' : '');
                },
              ),
              Wrap(spacing: 10, children: [
                FilledButton(
                    onPressed: running ? null : () => scan(count),
                    child: Text(running ? scanProgress.value! : 'Scan now')),
                OutlinedButton(
                    onPressed: running ? () => _stop = true : null,
                    child: const Text('Stop')),
                TextButton(
                    onPressed: dead == 0 ? null : _dead,
                    child: Text('Dead channels ($dead)')),
              ]),
            ]);
          },
        ),
      );
}
