import 'dart:convert';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';

/// Followed Kick channel names, saved on the phone.
final follows = ValueNotifier<List<String>>([]);

Future<void> loadFollows() async {
  try {
    follows.value =
        List<String>.from(jsonDecode(await getPref('follows') ?? '[]'));
  } catch (_) {}
}

Future<void> _toggle(String slug) async {
  final next = [...follows.value];
  if (!next.remove(slug)) next.add(slug);
  follows.value = next;
  await setPref('follows', jsonEncode(next));
}

class ChannelPage extends StatefulWidget {
  const ChannelPage({super.key, required this.slug, required this.fetch});
  final String slug;
  final Future<Map> Function(String path) fetch;
  @override
  State<ChannelPage> createState() => _ChannelState();
}

class _ChannelState extends State<ChannelPage> {
  late Future<Map> data = _load();

  Future<Map> _load() async =>
      (await widget.fetch('/channel?slug=${Uri.encodeQueryComponent(widget.slug)}'))[
          'channel'] as Map;

  Widget _image(String url, {double? height}) => url.startsWith('https://')
      ? Image.network(url,
          height: height,
          width: double.infinity,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const SizedBox())
      : const SizedBox();

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.slug)),
        body: FutureBuilder<Map>(
          future: data,
          builder: (context, s) {
            if (s.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (!s.hasData) {
              return Center(
                  child: TextButton(
                      onPressed: () => setState(() => data = _load()),
                      child: const Text('Channel পাওয়া গেল না। আবার চেষ্টা করুন')));
            }
            final c = s.data!;
            if (c['mature'] == true) {
              return const Center(child: Text('18+ channel দেখানো হয় না'));
            }
            final web = 'https://kick.com/${widget.slug}';
            final avatar = '${c['avatar']}';
            return ListView(padding: const EdgeInsets.all(14), children: [
              _image('${c['banner']}', height: 120),
              const SizedBox(height: 10),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(
                    radius: 28,
                    backgroundImage: avatar.startsWith('https://')
                        ? NetworkImage(avatar)
                        : null),
                title: Text('${c['name']}',
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                subtitle: Text(c['is_live'] == true
                    ? '🔴 LIVE · ${c['viewers']} watching'
                    : 'Offline'),
                trailing: ValueListenableBuilder<List<String>>(
                  valueListenable: follows,
                  builder: (_, f, __) => FilledButton(
                      onPressed: () => _toggle(widget.slug),
                      child: Text(
                          f.contains(widget.slug) ? 'Following' : 'Follow')),
                ),
              ),
              if (c['is_live'] == true) ...[
                Glass(
                  onTap: () => browse('${c['player']}'),
                  child: Column(children: [
                    _image('${c['thumb']}'),
                    Text('▶ ${c['title']}'),
                  ]),
                ),
                const SizedBox(height: 10),
              ],
              Text('${c['description']}'),
              const SizedBox(height: 10),
              Wrap(spacing: 8, children: [
                for (final e in {
                  'Live chat': 'https://kick.com/popout/${widget.slug}/chat',
                  'Videos': '$web/videos',
                  'Clips': '$web/clips',
                  'Schedule': '$web/about',
                  'Leaderboard': web,
                }.entries)
                  OutlinedButton(
                      onPressed: () => browse(e.value), child: Text(e.key)),
              ]),
            ]);
          },
        ),
      );
}
