import 'dart:convert';
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'theme.dart';

/// PlayerActivity.kt writes {"yyyy-MM-dd": {"channel": [seconds, bytes]}}.
class WrappedScreen extends StatefulWidget {
  const WrappedScreen({super.key});
  @override
  State<WrappedScreen> createState() => _WrappedState();
}

final _adultName = RegExp(
    r'^(JAVair\b|MissAV\b|SupJav\b|JavGG\b|nJAV\b)|adult|porn|hentai|xxx',
    caseSensitive: false);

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
        // Normalise once: build/graph cast blindly, so a corrupt or
        // older-shape pref must not crash the screen on every open.
        final raw = jsonDecode(s);
        final clean = <String, dynamic>{};
        if (raw is Map) {
          for (final d in raw.entries) {
            if (d.value is! Map) continue;
            final day = <String, dynamic>{};
            for (final c in (d.value as Map).entries) {
              final v = c.value;
              if (v is List && v.isNotEmpty && v[0] is num) {
                // Clamp negatives: graph bar height went negative and
                // asserted on a corrupt/older-shape pref.
                num nn(Object? x) => x is num && x > 0 ? x : 0;
                day['${c.key}'] = [nn(v[0]), v.length > 1 ? nn(v[1]) : 0];
              }
            }
            clean['${d.key}'] = day;
          }
        }
        setState(() => days = clean);
      }
    } catch (_) {}
  }

  String _time(num s) => s < 3600
      ? '${s ~/ 60} min'
      : '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
  String _size(num b) => b >= 1 << 30
      ? '${(b / (1 << 30)).toStringAsFixed(2)} GB'
      : b >= 1 << 20
          ? '${(b / (1 << 20)).toStringAsFixed(1)} MB'
          : '${b ~/ 1024} KB';

  bool _resetting = false;

  Future<void> _reset() async {
    if (_resetting) return; // double tap stacked two dialogs
    _resetting = true;
    try {
      await _resetOnce();
    } finally {
      _resetting = false;
    }
  }

  Future<void> _resetOnce() async {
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
    try {
      await setPref('wrapped', '');
    } catch (_) {
      return;
    }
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
    final most = secs.fold<num>(0, (a, v) => v > a ? v : a);
    final scale = most < 1 ? 1 : most;
    final color = Theme.of(context).colorScheme.primary;
    return Glass(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Last $count days · highest ${_time(most)}'),
        const SizedBox(height: 10),
        SizedBox(
          height: 80,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (final s in secs)
              Expanded(
                child: Container(
                  height: 3 + 77 * s / scale,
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
    final today = DateTime(now.year, now.month, now.day)
        .toIso8601String()
        .substring(0, 10);
    // Adult channel names stay out of the top list while the gate is
    // OFF or PIN-locked (same recognisable-name guard as Home).
    final adultName = _adultName;
    for (final d in days.entries) {
      if (d.key.compareTo(from) < 0 || d.key.compareTo(today) > 0) continue;
      for (final c in (d.value as Map).entries) {
        if (!AdultGate.open && adultName.hasMatch('${c.key}')) continue;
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
