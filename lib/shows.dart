import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'theme.dart';

/// Read-only view of Firestore "ownerShows". Nothing is written, so saved data is safe.
class ShowsScreen extends StatefulWidget {
  const ShowsScreen({super.key});
  @override
  State<ShowsScreen> createState() => _ShowsState();
}

class _ShowsState extends State<ShowsScreen> {
  List<Map>? all;
  String? error;
  String query = '';
  bool ratedOnly = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => error = null);
    try {
      final r = await const MethodChannel('onair').invokeListMethod<Map>('shows');
      final list = r ?? <Map>[];
      // Rated first (highest, 10+ above 10), then the rest in your own order.
      double score(Map m) =>
          m['r'] is num ? (m['r'] as num) + (m['p'] == true ? .001 : 0) : -1;
      num order(Map m) => m['o'] is num ? m['o'] as num : 0;
      list.sort((a, b) {
        final c = score(b).compareTo(score(a));
        return c != 0 ? c : order(a).compareTo(order(b));
      });
      if (mounted) setState(() => all = list);
    } catch (e) {
      if (mounted) {
        setState(() => error = 'My Shows আনা গেল না। Owner account-এ login ও internet দেখুন।');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = all;
    final rated = list?.where((m) => m['r'] is num).length ?? 0;
    final shown = (list ?? <Map>[])
        .where((m) =>
            (!ratedOnly || m['r'] is num) &&
            '${m['t']}'.toLowerCase().contains(query))
        .toList();
    return Scaffold(
      appBar: AppBar(title: const Text('My Shows')),
      body: error != null
          ? Center(
              child: TextButton(onPressed: _load, child: Text('$error\nRetry')))
          : list == null
              ? const Center(child: CircularProgressIndicator())
              : Column(children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Row(children: [
                      Expanded(
                        child: TextField(
                          decoration:
                              const InputDecoration(hintText: 'Search my shows'),
                          onChanged: (v) =>
                              setState(() => query = v.trim().toLowerCase()),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilterChip(
                        label: const Text('Rated'),
                        selected: ratedOnly,
                        onSelected: (v) => setState(() => ratedOnly = v),
                      ),
                    ]),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text('${list.length} shows · $rated rated'),
                  ),
                  Expanded(
                    child: ListView.builder(
                      padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
                      itemCount: shown.length,
                      itemBuilder: (_, i) => _tile(shown[i], list.indexOf(shown[i]) + 1),
                    ),
                  ),
                ]),
    );
  }

  Widget _tile(Map m, int rank) {
    final poster = '${m['pp'] ?? ''}';
    final r = m['r'];
    final va = m['va'];
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Glass(
        child: Row(children: [
          SizedBox(width: 38, child: Text(r is num ? '#$rank' : '–')),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 48,
              height: 70,
              child: poster.isEmpty
                  ? const Icon(Icons.movie_outlined)
                  : Image.network('https://image.tmdb.org/t/p/w154$poster',
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => const Icon(Icons.movie_outlined)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${m['t'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              Text('${m['ty'] == 'm' ? 'Movie' : 'Series'}'
                  '${va is num && va > 0 ? ' · TMDB ${va.toStringAsFixed(1)}' : ''}'),
            ]),
          ),
          if (r is num)
            Text(m['p'] == true ? '10+' : r.toStringAsFixed(2),
                style: const TextStyle(fontWeight: FontWeight.w800)),
        ]),
      ),
    );
  }
}
