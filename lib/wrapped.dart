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

  Future<void> _reset() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Wrapped-এর হিসাব মুছবেন?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false), child: const Text('না')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true), child: const Text('মুছুন')),
        ],
      ),
    );
    if (yes != true) return;
    await setPref('wrapped', '');
    if (mounted) setState(() => days = {});
  }

  /// One bar of watch time for each day, oldest on the left.
  Widget _graph() {
    final count = range == 7 ? 7 : 30;
    final now = DateTime.now();
    final secs = <num>[
      for (var i = count - 1; i >= 0; i--)
        ((days[DateTime(now.year, now.month, now.day - i)
                    .toIso8601String()
                    .substring(0, 10)] as Map?)
                ?.values
                .fold<num>(0, (a, v) => a + ((v as List)[0] as num))) ??
            0
    ];
    final most = secs.fold<num>(1, (a, v) => v > a ? v : a);
    final color = Theme.of(context).colorScheme.primary;
    return Glass(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Last $count days · highest ${_time(most == 1 ? 0 : most)}'),
        const SizedBox(height: 10),
        SizedBox(
          height: 80,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (final s in secs)
              Expanded(
                child: Container(
                  height: 3 + 77 * s / most,
                  margin: const EdgeInsets.symmetric(horizontal: 1),
                  decoration: BoxDecoration(
                      color: color.withValues(alpha: s == 0 ? .2 : .9),
                      borderRadius: BorderRadius.circular(3)),
                ),
              ),
          ]),
        ),
      ]),
    );
  }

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
        if (range != 1) ...[_graph(), const SizedBox(height: 14)],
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
        const SizedBox(height: 14),
        OutlinedButton(onPressed: _reset, child: const Text('Reset Wrapped data')),
      ]),
    );
  }
}
