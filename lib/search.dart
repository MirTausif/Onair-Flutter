import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'data.dart';

const _ch = MethodChannel('onair');

/// Every typed word must match; names starting with the query come first.
List<Channel> findChannels(List<Channel> all, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  final words = q.split(RegExp(r'\s+'));
  final first = <Channel>[], second = <Channel>[], rest = <Channel>[];
  for (final c in all) {
    final name = c.name.toLowerCase();
    final hay = '$name ${c.group.toLowerCase()}';
    if (!words.every(hay.contains)) continue;
    if (name.startsWith(q)) {
      first.add(c);
    } else if (name.contains(q)) {
      second.add(c);
    } else {
      rest.add(c);
    }
  }
  return [...first, ...second, ...rest];
}

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});
  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final input = TextEditingController();
  Timer? wait;
  List<Channel> results = [];
  List<String> recent = [];

  @override
  void initState() {
    super.initState();
    _loadRecent();
  }

  Future<void> _loadRecent() async {
    try {
      final s = await _ch.invokeMethod<String>('get', {'key': 'recent'});
      if (s != null && mounted) {
        setState(() => recent = List<String>.from(jsonDecode(s) as List));
      }
    } catch (e) {
      debugPrint('Recent searches: $e');
    }
  }

  Future<void> _saveRecent(List<String> next) async {
    setState(() => recent = next);
    await _ch.invokeMethod('set', {'key': 'recent', 'value': jsonEncode(next)});
  }

  void _search() {
    if (!mounted) return;
    setState(() => results =
        findChannels(library.value?.channels ?? const [], input.text));
  }

  void _typed(String _) {
    wait?.cancel();
    wait = Timer(const Duration(milliseconds: 250), _search);
  }

  Future<void> _open(int i) async {
    final list = results;
    final q = input.text.trim();
    if (await netType() == 'Offline') {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ইন্টারনেট সংযোগ নেই')));
      }
      return;
    }
    if (!mounted) return;
    await _saveRecent([q, ...recent.where((r) => r != q)].take(8).toList());
    final from = i < 50 ? 0 : i - 50;
    final near = list.sublist(from, (i + 51).clamp(0, list.length));
    await play([for (final c in near) c.url], [for (final c in near) c.name],
        i - from);
  }

  @override
  void dispose() {
    wait?.cancel();
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: TextField(
            controller: input,
            autofocus: true,
            onChanged: _typed,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            decoration: const InputDecoration(
                hintText: 'Search channels', border: InputBorder.none),
          ),
          actions: [
            IconButton(
              tooltip: 'Clear',
              icon: const Icon(Icons.close),
              onPressed: () {
                wait?.cancel();
                input.clear();
                _search();
              },
            ),
          ],
        ),
        body: input.text.trim().isEmpty
            ? ListView(children: [
                for (final r in recent)
                  ListTile(
                    leading: const Icon(Icons.history),
                    title: Text(r),
                    onTap: () {
                      input.text = r;
                      _search();
                    },
                  ),
                if (recent.isNotEmpty)
                  TextButton(
                      onPressed: () => _saveRecent([]),
                      child: const Text('Clear history')),
              ])
            : results.isEmpty
                ? const Center(child: Text('কিছু পাওয়া যায়নি'))
                : ListView.builder(
                    itemCount: results.length,
                    itemBuilder: (_, i) => ListTile(
                      title: Text(results[i].name, maxLines: 2),
                      subtitle: Text(results[i].category),
                      trailing: const Icon(Icons.play_arrow),
                      onTap: () => _open(i),
                    ),
                  ),
      );
}
