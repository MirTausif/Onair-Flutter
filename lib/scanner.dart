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
  library.addListener(_autoScan);
  _autoScan();
}

/// Runs one round by itself when the chosen number of days has passed.
Future<void> _autoScan() async {
  if (library.value == null) return;
  final days = int.tryParse(await getPref('recheck') ?? '') ?? 0;
  if (days == 0) return;
  final last = int.tryParse(await getPref('lastScan') ?? '') ?? 0;
  if (DateTime.now().millisecondsSinceEpoch - last < days * 86400000) return;
  await scan(int.tryParse(await getPref('scanCount') ?? '') ?? 100);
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
Future<void> scan(int count, {bool onlyDead = false}) async {
  if (scanProgress.value != null) return;
  _stop = false;
  scanProgress.value = '0';
  try {
    final web = [
      for (final c in library.value?.channels ?? <Channel>[])
        if (c.url.startsWith('http')) c.url
    ];
    var todo = web
        .where((u) => onlyDead
            ? scanStatus.value[u] == false
            : !scanStatus.value.containsKey(u))
        .toList();
    if (todo.isEmpty && !onlyDead) todo = web;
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
    await setPref('lastScan', '${DateTime.now().millisecondsSinceEpoch}');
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
  int count = 100, recheck = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final n = int.tryParse(await getPref('scanCount') ?? '');
    final d = int.tryParse(await getPref('recheck') ?? '');
    if (!mounted) return;
    setState(() {
      count = const [100, 200, 500].contains(n) ? n! : 100;
      recheck = const [0, 1, 3, 7].contains(d) ? d! : 0;
    });
  }

  Future<void> _dead() async {
    final gone = await removedChannels();
    var dead = [
      for (final c in library.value?.channels ?? <Channel>[])
        if (scanStatus.value[c.url] == false) c
    ];
    if (!mounted) return;
    Future<void> apply() async {
      await setPref('removed', jsonEncode(gone.toList()));
      await loadLibrary();
    }

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (_, set) => Column(children: [
          Wrap(spacing: 8, children: [
            TextButton(
                onPressed: dead.isEmpty
                    ? null
                    : () {
                        set(() {
                          gone.addAll(dead.map((c) => c.url));
                          dead = [];
                        });
                        apply();
                      },
                child: const Text('Remove all dead')),
            TextButton(
                onPressed: gone.isEmpty
                    ? null
                    : () {
                        set(gone.clear);
                        apply();
                      },
                child: Text('Restore removed (${gone.length})')),
          ]),
          Expanded(
            child: ListView.builder(
              itemCount: dead.length,
              itemBuilder: (_, i) => ListTile(
                title: Text(dead[i].name),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () {
                    set(() => gone.add(dead.removeAt(i).url));
                    apply();
                  },
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(padding: EdgeInsets.zero, 
        child: ListenableBuilder(
          listenable: Listenable.merge([scanStatus, scanProgress, hideDead]),
          builder: (context, _) {
            final dead = scanStatus.value.values.where((v) => !v).length;
            final running = scanProgress.value != null;
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Expanded(child: Text('Channels per round')),
                Pick<int>(title: 'Channels per round', value: count, items: const {100: '100', 200: '200', 500: '500'}, onChanged: (v) {
                    setState(() => count = v);
                    setPref('scanCount', '$count');
                  }),
              ]),
              Row(children: [
                const Expanded(child: Text('Re-check every')),
                Pick<int>(title: 'Re-check every', value: recheck, items: const {0: 'Off', 1: '1 day', 3: '3 days', 7: '7 days'}, onChanged: (v) {
                    setState(() => recheck = v);
                    setPref('recheck', '$recheck');
                  }),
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
                    onPressed: _dead,
                    child: Text('Dead channels ($dead)')),
                TextButton(
                    onPressed: dead == 0 || running
                        ? null
                        : () => scan(count, onlyDead: true),
                    child: const Text('Re-check dead')),
              ]),
            ]);
          },
        ),
      );
}
