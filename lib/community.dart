import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'theme.dart';

const _ch = MethodChannel('onair');

class CommunityScreen extends StatefulWidget {
  const CommunityScreen({super.key});
  @override
  State<CommunityScreen> createState() => _CommunityState();
}

class _CommunityState extends State<CommunityScreen> {
  final input = TextEditingController();
  Map? user;
  List messages = [];
  String? query; // null = search is closed

  List get _shown {
    final q = query?.toLowerCase() ?? '';
    if (q.isEmpty) return messages;
    return [
      for (final m in messages.cast<Map>())
        if (m['del'] != true &&
            '${m['name']} ${m['text']}'.toLowerCase().contains(q))
          m
    ];
  }

  /// Built from the loaded messages (newest first).
  void _members() {
    final people = <String, ({String name, int count, int last})>{};
    for (final m in messages.cast<Map>()) {
      final id = '${m['uid']}';
      final old = people[id];
      people[id] = (
        name: old?.name ?? '${m['name'] ?? 'User'}',
        count: (old?.count ?? 0) + 1,
        last: old?.last ?? (m['ts'] as num? ?? 0).toInt(),
      );
    }
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => ListView(shrinkWrap: true, children: [
        const ListTile(
            title: Text('Recent members'),
            subtitle: Text('সাম্প্রতিক message থেকে')),
        for (final p in people.values)
          ListTile(
            leading: CircleAvatar(
                child: Text(p.name.isEmpty ? '?' : p.name.characters.first)),
            title: Text(p.name),
            subtitle: Text(p.last == 0
                ? ''
                : 'Last message: ${DateTime.fromMillisecondsSinceEpoch(p.last).toString().substring(0, 16)}'),
            trailing: Text('${p.count}'),
          ),
      ]),
    );
  }

  @override
  void initState() {
    super.initState();
    _ch.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'chatUser') {
        setState(() => user = call.arguments as Map?);
      } else if (call.method == 'chatMessages') {
        setState(() => messages = call.arguments as List);
      } else if (call.method == 'chatError') {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('${call.arguments}')));
      }
    });
    _ch.invokeMethod('chatStart');
  }

  @override
  void dispose() {
    _ch.setMethodCallHandler(null);
    _ch.invokeMethod('chatStop');
    input.dispose();
    super.dispose();
  }

  void _send() {
    final text = input.text.trim();
    if (text.isEmpty) return;
    _ch.invokeMethod('chatSend', {'value': text});
    input.clear();
  }

  Future<void> _profile() async {
    final name = TextEditingController(text: '${user!['name']}');
    final action = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Profile'),
        content: TextField(controller: name, maxLength: 40),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, 'out'),
              child: const Text('Sign out')),
          FilledButton(
              onPressed: () => Navigator.pop(d, 'save'),
              child: const Text('Save')),
        ],
      ),
    );
    if (action == 'out') _ch.invokeMethod('chatSignOut');
    if (action == 'save') _ch.invokeMethod('chatRename', {'value': name.text});
  }

  Future<void> _delete(Map m) async {
    if (m['del'] == true) return;
    if (m['uid'] != user?['uid'] && user?['admin'] != true) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Message মুছবেন?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('না')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('মুছুন')),
        ],
      ),
    );
    if (yes == true) _ch.invokeMethod('chatDelete', {'value': m['id']});
  }

  /// Picture, GIF, sticker or video link, from the same hosts the old app used.
  (String, String)? _media(String text) {
    final m = RegExp(r'^\[(img|gif|sticker|vid)\](https://\S+)$').firstMatch(text);
    final host = Uri.tryParse(m?.group(2) ?? '')?.host ?? '';
    if (m == null ||
        !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com'))) {
      return null;
    }
    return (m.group(1)!, m.group(2)!);
  }

  void _view(String url) => showDialog<void>(
        context: context,
        builder: (d) => GestureDetector(
          onTap: () => Navigator.pop(d),
          child: InteractiveViewer(child: Image.network(url)),
        ),
      );

  Widget _content(Map m, Color color) {
    final text = m['del'] == true ? 'Message deleted' : '${m['text'] ?? ''}';
    final media = _media(text);
    if (media == null) {
      return Text(text, style: TextStyle(fontSize: 16, color: color));
    }
    final (kind, url) = media;
    if (kind == 'vid') {
      return TextButton.icon(
          onPressed: () => browse(url),
          icon: Icon(Icons.play_circle, color: color),
          label: Text('Video', style: TextStyle(color: color)));
    }
    return GestureDetector(
      onTap: () => _view(url),
      onLongPress: () => _delete(m),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Image.network(url,
            width: kind == 'sticker' ? 130 : 230,
            cacheWidth: 600,
            errorBuilder: (_, __, ___) =>
                Text('ছবি আনা গেল না', style: TextStyle(color: color))),
      ),
    );
  }

  DateTime? _time(Map m) {
    final ts = (m['ts'] as num? ?? 0).toInt();
    return ts == 0 ? null : DateTime.fromMillisecondsSinceEpoch(ts);
  }

  Widget _bubble(Map m, ColorScheme c) {
    final mine = m['uid'] == user?['uid'];
    final color = mine ? c.surface : c.onSurface;
    final t = _time(m);
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _delete(m),
        child: Container(
          constraints:
              BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .8),
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.fromLTRB(14, 9, 14, 7),
          decoration: BoxDecoration(
              color: mine ? c.onSurface : c.onSurface.withAlpha(20),
              border: Border.all(color: c.onSurface.withAlpha(40)),
              borderRadius: BorderRadius.circular(20)),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            if (!mine)
              Text('${m['name'] ?? 'User'}',
                  style: TextStyle(fontWeight: FontWeight.w700, color: color)),
            _content(m, color),
            if (t != null)
              Text(TimeOfDay.fromDateTime(t).format(context),
                  style: TextStyle(
                      fontSize: 10, color: color.withValues(alpha: .55))),
          ]),
        ),
      ),
    );
  }

  /// A date label is shown above the first message of each day.
  Widget _item(List list, int i, ColorScheme c) {
    final m = list[i] as Map;
    final t = _time(m);
    final older = i + 1 < list.length ? _time(list[i + 1] as Map) : null;
    final newDay = t != null &&
        (older == null || !DateUtils.isSameDay(t, older));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (newDay)
        Center(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Text(MaterialLocalizations.of(context).formatMediumDate(t!),
                style: TextStyle(fontSize: 12, color: c.onSurfaceVariant)),
          ),
        ),
      _bubble(m, c),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
          leading: IconButton.outlined(
              onPressed: () => Navigator.maybePop(context),
              icon: const Icon(Icons.arrow_back)),
          title: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Community',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                Text('Onair community', style: TextStyle(fontSize: 12)),
              ]),
          actions: [
        if (user != null) ...[
          IconButton(
              tooltip: 'Search',
              onPressed: () =>
                  setState(() => query = query == null ? '' : null),
              icon: Icon(query == null ? Icons.search : Icons.search_off)),
          IconButton(
              tooltip: 'Members',
              onPressed: _members,
              icon: const Icon(Icons.people_outline)),
          IconButton(
              tooltip: 'Profile',
              onPressed: _profile,
              icon: const Icon(Icons.person_outline)),
        ],
      ]),
      body: SafeArea(
        child: user == null
            ? Center(
                child: Glass(
                    onTap: () => _ch.invokeMethod('chatSignIn'),
                    child: const Text('Google দিয়ে Sign in')))
            : Column(children: [
                if (query != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: TextField(
                        autofocus: true,
                        onChanged: (v) => setState(() => query = v.trim()),
                        decoration: const InputDecoration(
                            hintText: 'Search in chat')),
                  ),
                Expanded(
                  child: ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.all(12),
                    itemCount: _shown.length,
                    itemBuilder: (_, i) => _item(_shown, i, c),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  child: Row(children: [
                    Expanded(
                        child: TextField(
                            controller: input,
                            onSubmitted: (_) => _send(),
                            decoration: const InputDecoration(
                                hintText: 'Write a message'))),
                    const SizedBox(width: 6),
                    IconButton.filled(
                        tooltip: 'Send',
                        onPressed: _send,
                        icon: const Icon(Icons.send)),
                  ]),
                ),
              ]),
      ),
    );
  }
}
