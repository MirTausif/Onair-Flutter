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
  List<String> recentNames = [];
  bool loading = true;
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
        if (mounted) setState(() => days = clean);
      }
    } catch (_) {}
    // Recent history (local pref) complements the wrapped totals;
    // adult names stay hidden while the gate is closed.
    try {
      final raw = await getPref('recent');
      if (raw != null && mounted) {
        final list = jsonDecode(raw);
        if (list is List) {
          setState(() => recentNames = [
                for (final m in list)
                  if (m is Map &&
                      '${m['n'] ?? ''}'.isNotEmpty &&
                      (AdultGate.open ||
                          !_adultName.hasMatch('${m['n']}')))
                    '${m['n']}'
              ].take(10).toList());
        }
      }
    } catch (_) {}
    if (mounted) setState(() => loading = false);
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
    num daySecs(String key) {
      final day = days[key];
      if (day is! Map) return 0;
      var sum = 0.0;
      for (final e in day.entries) {
        if (!AdultGate.open && _adultName.hasMatch('${e.key}')) continue;
        sum += ((e.value as List)[0] as num).toDouble();
      }
      return sum;
    }

    final secs = <num>[
      for (var i = count - 1; i >= 0; i--)
        daySecs(DateTime(now.year, now.month, now.day - i)
            .toIso8601String()
            .substring(0, 10))
    ];
    final most = secs.fold<num>(0, (a, v) => v > a ? v : a);
    final scale = most < 1 ? 1 : most;
    final color = OnairGlass.hue(context);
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
                      gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            color.withValues(alpha: s == 0 ? .18 : .55),
                            OnairGlass.blue
                                .withValues(alpha: s == 0 ? .18 : .95),
                          ]),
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
    // Honest derived stats, all from the same local pref: active
    // days in range, best day, daily average, channel count.
    final perDay = <String, num>{};
    for (final d in days.entries) {
      if (d.key.compareTo(from) < 0 || d.key.compareTo(today) > 0) continue;
      var sum = 0.0;
      for (final c in (d.value as Map).entries) {
        if (!AdultGate.open && adultName.hasMatch('${c.key}')) continue;
        sum += ((c.value as List)[0] as num).toDouble();
      }
      if (sum > 0) perDay[d.key] = sum;
    }
    final activeDays = perDay.length;
    final best = perDay.entries.fold<MapEntry<String, num>?>(
        null, (a, e) => a == null || e.value > a.value ? e : a);
    final rangeDays = range == 0 ? activeDays : range;
    Widget stat(String label, String value) => SizedBox(
          width: 150,
          child: Glass(
            padding: const EdgeInsets.all(14),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(value,
                      style: const TextStyle(
                          fontSize: 19, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 2),
                  Text(label, style: const TextStyle(fontSize: 12)),
                ]),
          ),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('My TV Wrapped')),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.all(14), children: [
              Wrap(spacing: 8, children: [
                for (final e in {1: 'Today', 7: '7 days', 30: '30 days', 0: 'All'}.entries)
                  ChoiceChip(
                      label: Text(e.value),
                      selected: range == e.key,
                      onSelected: (_) => setState(() => range = e.key)),
              ]),
              const SizedBox(height: 14),
              // Hero: the old "My TV Wrapped" card, purple-blue glass.
              Container(
                decoration: OnairGlass.card(context,
                    radius: 26, glow: true, hero: true),
                padding: const EdgeInsets.all(20),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('My TV Wrapped',
                          style: TextStyle(
                              fontSize: 22, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 6),
                      Text(secs == 0
                          ? 'এই সময়ে এখনো দেখা হয়নি'
                          : 'Watch time: ${_time(secs)} · Data: ${_size(bytes)}'),
                      if (top.isNotEmpty)
                        Text(
                            'সবচেয়ে বেশি: ${top.first.key} (${_time(top.first.value[0])})'),
                    ]),
              ),
              const SizedBox(height: 14),
              if (secs == 0 && top.isEmpty)
                Glass(
                  child: Column(children: [
                    const Icon(Icons.bar_chart_outlined, size: 40),
                    const SizedBox(height: 8),
                    const Text('এখনো কোনো হিসাব নেই',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    const Text(
                        'Channel দেখলেই এখানে সময়, data আর top channel '
                        'জমবে — সব হিসাব এই phone-এই থাকে।',
                        textAlign: TextAlign.center),
                  ]),
                )
              else ...[
                Wrap(spacing: 10, runSpacing: 10, children: [
                  stat('Watch time', _time(secs)),
                  stat('Data used', _size(bytes)),
                  stat('Active days', '$activeDays'),
                  stat('Channels', '${total.length}'),
                  stat('Daily average',
                      rangeDays == 0 ? '—' : _time(secs / rangeDays)),
                  stat('Best day',
                      best == null ? '—' : '${best.key} · ${_time(best.value)}'),
                ]),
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
                const SizedBox(height: 6),
                for (var i = 0; i < top.length && i < 10; i++)
                  ListTile(
                    leading: CircleAvatar(
                        radius: 15,
                        backgroundColor: OnairGlass.hue(context)
                            .withValues(alpha: .25),
                        child: Text('${i + 1}',
                            style: const TextStyle(
                                fontWeight: FontWeight.w800))),
                    title: Text(top[i].key,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: secs > 0
                        ? LinearProgressIndicator(
                            value: (top[i].value[0] / secs)
                                .clamp(0.0, 1.0)
                                .toDouble(),
                            minHeight: 5,
                            color: OnairGlass.hue(context))
                        : null,
                    trailing: Text(
                        '${_time(top[i].value[0])} · ${_size(top[i].value[1])}'),
                  ),
              ],
              if (recentNames.isNotEmpty) ...[
                const SizedBox(height: 14),
                const Text('Recently watched',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final n in recentNames) Chip(label: Text(n)),
                ]),
              ],
              const SizedBox(height: 14),
              OutlinedButton(
                  onPressed: _reset, child: const Text('Reset Wrapped data')),
            ]),
    );
  }
}
