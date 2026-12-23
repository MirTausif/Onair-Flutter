import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'data.dart';
import 'theme.dart';
import 'i18n.dart' show tr;

/// url -> working. Unchecked channels are not in the map.
final scanStatus = ValueNotifier<Map<String, bool>>({});
final hideDead = ValueNotifier<bool>(false);
final scanProgress = ValueNotifier<String?>(null); // null = idle
bool _stop = false;
bool _listening = false;
bool _autoBusy = false;

Future<void> loadScan() async {
  try {
    final s = await getPref('scan');
    if (s != null && s.isNotEmpty) {
      // Keep valid entries only: one corrupt value used to throw in
      // Map.from, lose the whole scan map, and (same try) stop
      // hideDead below from ever loading.
      final dynamic decoded = jsonDecode(s);
      if (decoded is Map) {
        scanStatus.value = {
          for (final e in decoded.entries)
            if (e.value is bool) '${e.key}': e.value as bool
        };
      }
    }
  } catch (_) {}
  hideDead.value = await getPref('hideDead') == '1';
  if (!_listening) {
    _listening = true;
    library.addListener(_autoScan);
  }
  _autoScan();
}

/// Runs one round by itself when the chosen number of days has passed.
Future<void> _autoScan() async {
  if (library.value == null || _autoBusy) return;
  _autoBusy = true;
  try {
    await _autoScanInner();
  } finally {
    _autoBusy = false;
  }
}

Future<void> _autoScanInner() async {
  if (await getPref('scannerOn') == '0') return; // Scanner on toggle
  // Hours now (old app: 1/6/12 hours, 1/3/7 days); migrate the old
  // day-only 'recheck' pref when the new key was never written.
  var hours = int.tryParse(await getPref('recheckHours') ?? '');
  if (hours == null) {
    final days = int.tryParse(await getPref('recheck') ?? '') ?? 0;
    hours = days > 0 ? days * 24 : 0;
  }
  if (hours <= 0) return;
  final last = int.tryParse(await getPref('lastScan') ?? '') ?? 0;
  if (DateTime.now().millisecondsSinceEpoch - last < hours * 3600000) return;
  final count = int.tryParse(await getPref('scanCount') ?? '') ?? 100;
  await scan(count == 0 ? 100 : count); // -1 = All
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
    todo = count < 0 ? todo : todo.take(count).toList(); // -1 = All
    // Mutate one working copy: spreading the whole (up to 16k-entry)
    // status map every 5 channels was O(n^2) copying per round.
    // Progress updates already rebuild listeners reading the map.
    final working = {...scanStatus.value};
    scanStatus.value = working;
    for (var i = 0; i < todo.length && !_stop; i += 5) {
      final part = todo.skip(i).take(5).toList();
      final ok = await Future.wait(part.map(_alive));
      for (var j = 0; j < part.length; j++) {
        working[part[j]] = ok[j];
      }
      scanProgress.value = '${i + part.length}/${todo.length}';
    }
    scanStatus.value = {...working};
    await setPref('scan', jsonEncode(scanStatus.value));
    // A stopped round is not a completed round: don't suppress the
    // next auto re-check for days because of it.
    if (!_stop) {
      await setPref('lastScan', '${DateTime.now().millisecondsSinceEpoch}');
      // 'Delete permanently': channels found dead THIS round go to the
      // removed list (same store the Dead sheet uses, so Restore there
      // can still undo). 'Move to Dead list' (default) only marks them.
      if (await getPref('deadAction') == 'delete') {
        final deadNow = [for (final u in todo) if (working[u] == false) u];
        if (deadNow.isNotEmpty) {
          final gone = await removedChannels()..addAll(deadNow);
          await setPref('removed', jsonEncode(gone.toList()));
          await loadLibrary();
        }
      }
    }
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
  int count = 100, recheck = 0; // recheck in hours; count -1 = All
  bool scannerOn = true;
  String deadAction = 'list';
  bool _touched = false; // pick before load lands wins

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final n = int.tryParse(await getPref('scanCount') ?? '');
    var h = int.tryParse(await getPref('recheckHours') ?? '');
    if (h == null) {
      final d = int.tryParse(await getPref('recheck') ?? '') ?? 0;
      h = d > 0 ? d * 24 : 0;
    }
    final on = await getPref('scannerOn');
    final act = await getPref('deadAction');
    if (!mounted || _touched) return;
    setState(() {
      count = const [25, 50, 100, 250, 500, -1].contains(n) ? n! : 100;
      recheck = const [0, 1, 6, 12, 24, 72, 168].contains(h) ? h! : 0;
      scannerOn = on != '0';
      deadAction = act == 'delete' ? 'delete' : 'list';
    });
  }

  bool _deadOpen = false;

  Future<void> _dead() async {
    if (_deadOpen) return; // double tap stacked two sheets
    _deadOpen = true;
    try {
      await _deadOnce();
    } finally {
      _deadOpen = false;
    }
  }

  Future<void> _deadOnce() async {
    final gone = await removedChannels();
    var dead = [
      for (final c in library.value?.channels ?? <Channel>[])
        if (scanStatus.value[c.url] == false) c
    ];
    if (!mounted) return;
    Future<void> apply() async {
      try {
        await setPref('removed', jsonEncode(gone.toList()));
        await loadLibrary();
      } catch (e) {
        debugPrint('Dead-channel apply failed: $e');
      }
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
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Scanner on'),
                subtitle: Text(tr('When off, there is no automatic re-check; Scan now still works.')),
                value: scannerOn,
                onChanged: (v) {
                  _touched = true;
                  setState(() => scannerOn = v);
                  setPref('scannerOn', v ? '1' : '0');
                },
              ),
              Row(children: [
                const Expanded(child: Text('Channels per round')),
                Pick<int>(title: 'Channels per round', value: count, items: const {25: '25', 50: '50', 100: '100', 250: '250', 500: '500', -1: 'All'}, onChanged: (v) {
                    _touched = true;
                    setState(() => count = v);
                    setPref('scanCount', '$v');
                  }),
              ]),
              Row(children: [
                const Expanded(child: Text('Re-check every')),
                Pick<int>(title: 'Re-check every', value: recheck, items: const {0: 'Off', 1: '1 hour', 6: '6 hours', 12: '12 hours', 24: '1 day', 72: '3 days', 168: '7 days'}, onChanged: (v) {
                    _touched = true;
                    setState(() => recheck = v);
                    setPref('recheckHours', '$v');
                    // Keep the legacy day key roughly in step.
                    setPref('recheck', '${v ~/ 24}');
                  }),
              ]),
              Row(children: [
                const Expanded(child: Text('When a channel is dead')),
                Pick<String>(title: 'When a channel is dead', value: deadAction, items: const {'list': 'Move to Dead list', 'delete': 'Delete permanently'}, onChanged: (v) {
                    _touched = true;
                    setState(() => deadAction = v);
                    setPref('deadAction', v);
                  }),
              ]),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show only working channels (hide red dot)'),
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
