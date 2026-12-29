import 'dart:convert';
import 'package:flutter/material.dart';
import 'adult.dart' show AdultGate;
import 'bridge.dart';
import 'i18n.dart';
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
  int range = 7; // 1 today, 7 days, -1 this month, 0 all
  bool byData = false;
  String? since; // first tracked day, stored only on this phone

  @override
  void initState() {
    super.initState();
    _load();
  }

  static String _dayKey(DateTime d) =>
      DateTime(d.year, d.month, d.day).toIso8601String().substring(0, 10);

  static bool _isDay(String key) {
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(key);
    if (m == null) return false;
    final y = int.parse(m[1]!), mo = int.parse(m[2]!), d = int.parse(m[3]!);
    final dt = DateTime(y, mo, d);
    return dt.year == y && dt.month == mo && dt.day == d;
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
            if (d.value is! Map || !_isDay('${d.key}')) continue;
            final day = <String, dynamic>{};
            for (final c in (d.value as Map).entries) {
              final v = c.value;
              if (v is List && v.isNotEmpty && v[0] is num) {
                // Clamp negatives: graph bar height went negative and
                // asserted on a corrupt/older-shape pref.
                num nn(Object? x) => x is num && x > 0 ? x : 0;
                if ('${c.key}'.trim().isEmpty) continue;
                day['${c.key}'] = [nn(v[0]), v.length > 1 ? nn(v[1]) : 0];
              }
            }
            clean['${d.key}'] = day;
          }
        }
        if (mounted) setState(() => days = clean);
      }
    } catch (_) {}
    // "Since" = the earlier of the stored start day and the
    // oldest day with data; first ever open starts today. It is
    // a phone-only pref, like the totals themselves.
    try {
      final stored = await getPref('wrappedSince');
      final today = _dayKey(DateTime.now());
      var start = _isDay(stored ?? '') && stored!.compareTo(today) <= 0
          ? stored
          : today;
      for (final key in days.keys) {
        if (key.compareTo(start) < 0) start = key;
      }
      since = start;
      if (stored != start) await setPref('wrappedSince', start);
    } catch (_) {
      since ??= _dayKey(DateTime.now());
    }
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
                      (AdultGate.open || !_adultName.hasMatch('${m['n']}')))
                    '${m['n']}'
              ].take(10).toList());
        }
      }
    } catch (_) {}
    if (mounted) setState(() => loading = false);
  }

  // Real small usage must not read as fake 0 min / 0 KB.
  String _time(num s) => s > 0 && s < 60
      ? '${s.round()} sec'
      : s < 3600
          ? '${s ~/ 60} min'
          : '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
  String _size(num b) => b >= 1 << 30
      ? '${(b / (1 << 30)).toStringAsFixed(2)} GB'
      : b >= 1 << 20
          ? '${(b / (1 << 20)).toStringAsFixed(1)} MB'
          : b > 0 && b < 1024
              ? '${b.round()} B'
              : '${(b / 1024).toStringAsFixed(b > 0 && b < 10240 ? 1 : 0)} KB';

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
    final yes = await showGlassDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Reset Wrapped data?')),
        content: Text(tr('Watch time, data used and top channels on this phone '
            'will be cleared.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Reset'))),
        ],
      ),
    );
    if (yes != true) return;
    try {
      await setPref('wrapped', '');
      await setPref('wrappedSince', _dayKey(DateTime.now()));
    } catch (_) {
      return;
    }
    if (mounted) {
      setState(() {
        days = {};
        since = _dayKey(DateTime.now());
      });
    }
  }

  /// One bar of watch time for each day, oldest on the left.
  Widget _graph() {
    final now = DateTime.now();
    final count = range == 7
        ? 7
        : range == -1
            ? now.day
            : 30;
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
        Text(range == -1
            ? '${tr('This month')} · ${tr('highest')} ${_time(most)}'
            : '${tr('Last {n} days').replaceAll('{n}', '$count')} · '
                '${tr('highest')} ${_time(most)}'),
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
        : range == -1
            ? _dayKey(DateTime(now.year, now.month, 1))
            : _dayKey(DateTime(now.year, now.month, now.day - range + 1));
    final total = <String, List<num>>{};
    final today = _dayKey(now);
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
    // A channel with zero of the chosen measure is not a top
    // channel: empty ranges show "Nothing yet", never 0 rows.
    final top = total.entries.where((e) => e.value[k] > 0).toList()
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
    final rangeDays = range == 0
        ? (perDay.isEmpty
            ? 0
            : DateTime(now.year, now.month, now.day)
                    .difference(
                        DateTime.parse((perDay.keys.toList()..sort()).first))
                    .inDays +
                1)
        : range == -1
            ? now.day
            : range;
    final watched = total.values.where((v) => v[0] > 0).length;
    final topByTime = total.entries.where((e) => e.value[0] > 0).toList()
      ..sort((a, b) => b.value[0].compareTo(a.value[0]));
    Widget stat(String label, String value) => SizedBox(
          width: 150,
          child: Glass(
            padding: const EdgeInsets.all(14),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(value,
                  style: const TextStyle(
                      fontSize: 19, fontWeight: FontWeight.w800)),
              const SizedBox(height: 2),
              Text(label, style: const TextStyle(fontSize: 12)),
            ]),
          ),
        );
    Widget note(String text) => Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(text,
              style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        );
    return Scaffold(
      appBar: AppBar(automaticallyImplyLeading: false, title: Text(tr('My TV Wrapped'))),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.all(14), children: [
              Wrap(spacing: 8, children: [
                for (final e in {
                  1: 'Today',
                  7: '7 days',
                  -1: 'This month',
                  0: 'All'
                }.entries)
                  ChoiceChip(
                      label: Text(tr(e.value)),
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
                      Text(tr('My TV Wrapped'),
                          style: const TextStyle(
                              fontSize: 22, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 4),
                      Text(
                          '${tr('Since')} ${since ?? today} · '
                          '${tr('stored only on this phone')}',
                          style: const TextStyle(fontSize: 12)),
                      const SizedBox(height: 6),
                      Text(secs == 0 && bytes == 0
                          ? tr('Nothing watched in this range yet')
                          : '${tr('Watch time')}: ${_time(secs)} · '
                              '${tr('Data used')}: ${_size(bytes)}'),
                      if (topByTime.isNotEmpty)
                        Text('${tr('Top channel')}: ${topByTime.first.key} '
                            '(${_time(topByTime.first.value[0])})'),
                    ]),
              ),
              const SizedBox(height: 14),
              // Always shown, even at zero (old sheet: 0 min / 0 KB).
              Row(children: [
                Expanded(child: stat(tr('Watch time'), _time(secs))),
                const SizedBox(width: 10),
                Expanded(child: stat(tr('Data used'), _size(bytes))),
              ]),
              note(tr('Watch time and data are counted only while a '
                  'channel is playing in Onair. Everything here is '
                  'stored only on this phone — nothing is uploaded.')),
              if (secs > 0 || bytes > 0) ...[
                const SizedBox(height: 14),
                Wrap(spacing: 10, runSpacing: 10, children: [
                  stat(tr('Active days'), '$activeDays'),
                  stat(tr('Channels'), '$watched'),
                  stat(tr('Daily average'),
                      rangeDays == 0 ? '—' : _time(secs / rangeDays)),
                  stat(
                      tr('Best day'),
                      best == null
                          ? '—'
                          : '${best.key} · ${_time(best.value)}'),
                ]),
                const SizedBox(height: 14),
                if (range != 1) ...[_graph(), const SizedBox(height: 14)],
              ],
              const SizedBox(height: 6),
              Text(tr('Top channels'),
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                ChoiceChip(
                    label: Text(tr('By time')),
                    selected: !byData,
                    onSelected: (_) => setState(() => byData = false)),
                ChoiceChip(
                    label: Text(tr('By data')),
                    selected: byData,
                    onSelected: (_) => setState(() => byData = true)),
              ]),
              const SizedBox(height: 6),
              if (top.isEmpty)
                Glass(
                  child: Column(children: [
                    const Icon(Icons.bar_chart_outlined, size: 40),
                    const SizedBox(height: 8),
                    Text(tr('Nothing yet'),
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text(
                        tr('Watch a channel and your watch time, data '
                            'used and top channels will appear here.'),
                        textAlign: TextAlign.center),
                  ]),
                )
              else
                for (var i = 0; i < top.length && i < 10; i++)
                  ListTile(
                    leading: CircleAvatar(
                        radius: 15,
                        backgroundColor:
                            OnairGlass.hue(context).withValues(alpha: .25),
                        child: Text('${i + 1}',
                            style:
                                const TextStyle(fontWeight: FontWeight.w800))),
                    title: Text(top[i].key,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: (byData ? bytes : secs) > 0
                        ? LinearProgressIndicator(
                            value: (top[i].value[k] / (byData ? bytes : secs))
                                .clamp(0.0, 1.0)
                                .toDouble(),
                            minHeight: 5,
                            color: OnairGlass.hue(context))
                        : null,
                    trailing: Text(
                        '${_time(top[i].value[0])} · ${_size(top[i].value[1])}'),
                  ),
              if (recentNames.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text(tr('Recently watched'),
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final n in recentNames) Chip(label: Text(n)),
                ]),
              ],
              const SizedBox(height: 18),
              OutlinedButton(
                  onPressed: _reset, child: Text(tr('Reset Wrapped data'))),
              note(tr('Reset clears watch time, data used and top '
                  'channels on this phone, and starts counting again '
                  'from today.')),
            ]),
    );
  }
}
