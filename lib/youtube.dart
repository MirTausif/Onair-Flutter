import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'bridge.dart';
import 'theme.dart';

/// Native YouTube home, search, channel and video pages (YouTube Data API).
/// Videos play on YouTube's own page.
class YouTubeScreen extends StatefulWidget {
  const YouTubeScreen({super.key, this.channelId, this.title = 'YouTube'});
  final String? channelId;
  final String title;
  @override
  State<YouTubeScreen> createState() => _YouTubeState();
}

class _YouTubeState extends State<YouTubeScreen> {
  final keyBox = TextEditingController();
  String key = '', find = '';
  List<Map> videos = [];
  List<Map<String, dynamic>> subs = [];
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    keyBox.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    key = await getPref('ytKey') ?? '';
    try {
      subs = List<Map<String, dynamic>>.from(
          jsonDecode(await getPref('ytSubs') ?? '[]'));
    } catch (_) {}
    await _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      loading = key.isNotEmpty;
      error = null;
    });
    if (key.isEmpty) return;
    final search = find.isNotEmpty || widget.channelId != null;
    final uri = Uri.https(
        'www.googleapis.com', '/youtube/v3/${search ? 'search' : 'videos'}', {
      'key': key,
      'part': 'snippet',
      'maxResults': '25',
      if (search) 'type': 'video' else ...{'chart': 'mostPopular', 'regionCode': 'BD'},
      if (find.isNotEmpty) 'q': find,
      if (widget.channelId != null) 'channelId': widget.channelId!,
      if (widget.channelId != null && find.isEmpty) 'order': 'date',
    });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final res = await (await client.getUrl(uri)).close();
      final json = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      if (res.statusCode != 200) throw HttpException('${res.statusCode}');
      videos = (json['items'] as List).cast<Map>();
    } catch (_) {
      error = 'আনা গেল না। Internet, API key বা আজকের limit দেখুন।';
    } finally {
      client.close();
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _saveKey() async {
    key = keyBox.text.trim();
    await setPref('ytKey', key);
    await _load();
  }

  Future<void> _subscribe(String id, String name) async {
    setState(() {
      if (subs.any((s) => s['id'] == id)) {
        subs.removeWhere((s) => s['id'] == id);
      } else {
        subs.add({'id': id, 'name': name});
      }
    });
    await setPref('ytSubs', jsonEncode(subs));
  }

  Future<void> _channel(String id, String name) async {
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => YouTubeScreen(channelId: id, title: name)));
    try {
      subs = List<Map<String, dynamic>>.from(
          jsonDecode(await getPref('ytSubs') ?? '[]'));
    } catch (_) {}
    if (mounted) setState(() {});
  }

  String _id(Map v) =>
      v['id'] is String ? v['id'] as String : '${(v['id'] as Map)['videoId']}';

  Widget _thumb(Map s) => ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Image.network('${s['thumbnails']?['medium']?['url']}',
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(Icons.smart_display)),
        ),
      );

  /// The video page.
  void _open(Map v) {
    final s = v['snippet'] as Map;
    final channel = '${s['channelId']}', name = '${s['channelTitle']}';
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => ListView(padding: const EdgeInsets.all(14), children: [
        _thumb(s),
        const SizedBox(height: 10),
        Text('${s['title']}',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
        const SizedBox(height: 10),
        FilledButton(
            onPressed: () => browse('https://m.youtube.com/watch?v=${_id(v)}'),
            child: const Text('▶ Watch')),
        ListTile(
          title: Text(name),
          onTap: () {
            Navigator.pop(sheet);
            _channel(channel, name);
          },
        ),
        Text('${s['description']}'),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: ListView(padding: const EdgeInsets.all(14), children: [
          TextField(
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
                hintText: 'Search YouTube', prefixIcon: Icon(Icons.search)),
            onSubmitted: (v) {
              find = v.trim();
              _load();
            },
          ),
          const SizedBox(height: 8),
          if (widget.channelId == null)
            Wrap(spacing: 8, children: [
              for (final s in subs)
                ActionChip(
                    label: Text('${s['name']}'),
                    onPressed: () => _channel('${s['id']}', '${s['name']}')),
            ])
          else
            FilledButton(
                onPressed: () => _subscribe(widget.channelId!, widget.title),
                child: Text(subs.any((s) => s['id'] == widget.channelId)
                    ? 'Subscribed'
                    : 'Subscribe')),
          if (key.isEmpty && !loading) ...[
            const Text('YouTube Data API key দিন (একবারই লাগবে)'),
            TextField(controller: keyBox, obscureText: true),
            FilledButton(onPressed: _saveKey, child: const Text('Save')),
          ],
          if (loading) const Center(child: CircularProgressIndicator()),
          if (error != null) ...[
            Text(error!),
            TextButton(
                onPressed: () {
                  setState(() {
                    key = '';
                    error = null;
                  });
                },
                child: const Text('API key বদলান')),
          ],
          if (!loading && error == null)
            for (final v in videos)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Glass(
                  radius: 22,
                  padding: const EdgeInsets.all(10),
                  onTap: () => _open(v),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _thumb(v['snippet'] as Map),
                        Text('${v['snippet']['title']}',
                            maxLines: 2,
                            style:
                                const TextStyle(fontWeight: FontWeight.w700)),
                        Text('${v['snippet']['channelTitle']}',
                            style: const TextStyle(fontSize: 12)),
                      ]),
                ),
              ),
        ]),
      );
}
