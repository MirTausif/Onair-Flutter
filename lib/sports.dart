import 'package:flutter/material.dart';
import 'show.dart' show getJson;

const _leagues = {
  'eng.1': 'Premier League',
  'esp.1': 'La Liga',
  'ita.1': 'Serie A',
  'ger.1': 'Bundesliga',
  'fra.1': 'Ligue 1',
  'uefa.champions': 'Champions League',
};

class SportsScreen extends StatefulWidget {
  const SportsScreen({super.key});
  @override
  State<SportsScreen> createState() => _SportsScreenState();
}

class _SportsScreenState extends State<SportsScreen> {
  int day = 0;
  late Future<List<(String, List)>> data = _load();

  Future<List<(String, List)>> _load() async {
    final d = DateTime.now().add(Duration(days: day));
    final ymd = '${d.year}${'${d.month}'.padLeft(2, '0')}${'${d.day}'.padLeft(2, '0')}';
    var failed = 0;
    final all = await Future.wait(_leagues.entries.map((l) async {
      try {
        final j = await getJson(Uri.https('site.api.espn.com',
            '/apis/site/v2/sports/soccer/${l.key}/scoreboard', {'dates': ymd}));
        return (l.value, j['events'] as List);
      } catch (e) {
        failed++;
        return (l.value, const []);
      }
    }));
    if (failed == _leagues.length) throw Exception('offline');
    return all.where((l) => l.$2.isNotEmpty).toList();
  }

  void _reload([int? d]) => setState(() {
        day = d ?? day;
        data = _load();
      });

  Widget _match(Map e) {
    final comp = e['competitions'][0];
    Map side(String s) =>
        (comp['competitors'] as List).firstWhere((c) => c['homeAway'] == s);
    final state = e['status']['type']['state'];
    final home = side('home'), away = side('away');
    final time = TimeOfDay.fromDateTime(DateTime.parse(e['date']).toLocal());
    return Card(
      child: ListTile(
        title: Text('${home['team']['displayName']}\n${away['team']['displayName']}'),
        subtitle: Text(state == 'pre'
            ? time.format(context)
            : '${e['status']['type']['shortDetail']}'),
        trailing: Text(
            state == 'pre' ? '—' : '${home['score']}\n${away['score']}',
            style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                color: state == 'in' ? Colors.redAccent : null)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return RefreshIndicator(
      onRefresh: () async {
        _reload();
        try {
          await data;
        } catch (_) {}
      },
      child: ListView(
        padding: EdgeInsets.fromLTRB(14, pad.top + 14, 14, pad.bottom + 16),
        children: [
          const Text('Sports', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
          Wrap(spacing: 8, children: [
            for (final d in const {-1: 'Yesterday', 0: 'Today', 1: 'Tomorrow'}.entries)
              ChoiceChip(
                  label: Text(d.value),
                  selected: day == d.key,
                  onSelected: (_) => _reload(d.key)),
          ]),
          FutureBuilder<List<(String, List)>>(
            future: data,
            builder: (_, s) {
              if (s.connectionState != ConnectionState.done) {
                return const LinearProgressIndicator();
              }
              if (s.hasError) {
                return TextButton(onPressed: _reload, child: const Text('লোড হয়নি। আবার চেষ্টা করুন'));
              }
              if (s.data!.isEmpty) return const Text('এই দিনে কোনো ম্যাচ নেই।');
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                for (final l in s.data!) ...[
                  Padding(
                      padding: const EdgeInsets.only(top: 16, bottom: 6),
                      child: Text(l.$1, style: const TextStyle(fontWeight: FontWeight.w700))),
                  for (final e in l.$2) _match(e as Map),
                ],
              ]);
            },
          ),
        ],
      ),
    );
  }
}
