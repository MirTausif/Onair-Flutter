import 'dart:convert';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';

/// PlayerActivity.kt writes {"yyyy-MM-dd": {"channel": [seconds, bytes]}}.
class WrappedScreen extends StatefulWidget {
  const WrappedScreen({super.key});
  @override
  State<WrappedScreen> createState() => _WrappedState();
}

class _WrappedState extends State<WrappedScreen> {
  Map<String, dynamic> days = {};
  int range = 7; // 0 = all
  bool byData = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await getPref('wrapped');
      if (s != null && s.isNotEmpty && mounted) {
        setState(() => days = jsonDecode(s) as Map<String, dynamic>);
      }
    } catch (_) {}
  }

  String _time(num s) => s < 3600
      ? '${s ~/ 60} min'
      : '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
  String _size(num b) => b >= 1 << 30
      ? '${(b / (1 << 30)).toStringAsFixed(2)} GB'
      : '${(b / (1 << 20)).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final from = range == 0
        ? ''
        : DateTime(now.year, now.month, now.day - range + 1)
            .toIso8601String()
            .substring(0, 10);
    final total = <String, List<num>>{};
    for (final d in days.entries) {
      if (d.key.compareTo(from) < 0) continue;
      for (final c in (d.value as Map).entries) {
        final t = total.putIfAbsent(c.key as String, () => [0, 0]);
        t[0] += (c.value as List)[0] as num;
        t[1] += (c.value as List)[1] as num;
      }
    }
    final k = byData ? 1 : 0;
    final top = total.entries.toList()
      ..sort((a, b) => b.value[k].compareTo(a.value[k]));
    final secs = total.values.fold<num>(0, (a, v) => a + v[0]);
    final bytes = total.values.fold<num>(0, (a, v) => a + v[1]);
    return Scaffold(
      appBar: AppBar(title: const Text('My TV Wrapped')),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        Wrap(spacing: 8, children: [
          for (final e in {1: 'Today', 7: '7 days', 30: '30 days', 0: 'All'}.entries)
            ChoiceChip(
                label: Text(e.value),
                selected: range == e.key,
                onSelected: (_) => setState(() => range = e.key)),
        ]),
        const SizedBox(height: 14),
        Glass(child: Text('Watch time: ${_time(secs)}\nData used: ${_size(bytes)}')),
        const SizedBox(height: 14),
        Wrap(spacing: 8, children: [
          ChoiceChip(
              label: const Text('By time'),
              selected: !byData,
              onSelected: (_) => setState(() => byData = false)),
          ChoiceChip(
              label: const Text('By data'),
              selected: byData,
              onSelected: (_) => setState(() => byData = true)),
        ]),
        for (var i = 0; i < top.length && i < 10; i++)
          ListTile(
            leading: Text('${i + 1}'),
            title: Text(top[i].key, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Text('${_time(top[i].value[0])} · ${_size(top[i].value[1])}'),
          ),
        if (top.isEmpty) const ListTile(title: Text('এখনো কোনো হিসাব নেই')),
      ]),
    );
  }
}
