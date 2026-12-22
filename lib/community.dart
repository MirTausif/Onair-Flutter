import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

  Widget _bubble(Map m, ColorScheme c) {
    final mine = m['uid'] == user?['uid'];
    final color = mine ? c.surface : c.onSurface;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _delete(m),
        child: Container(
          constraints:
              BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .8),
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.fromLTRB(14, 9, 14, 9),
          decoration: BoxDecoration(
              color: mine ? c.onSurface : c.onSurface.withAlpha(24),
              borderRadius: BorderRadius.circular(18)),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (!mine)
              Text('${m['name'] ?? 'User'}',
                  style: TextStyle(fontWeight: FontWeight.w700, color: color)),
            Text(m['del'] == true ? 'Message deleted' : '${m['text'] ?? ''}',
                style: TextStyle(fontSize: 16, color: color)),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Community'), actions: [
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
                    itemBuilder: (_, i) => _bubble(_shown[i] as Map, c),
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
                    IconButton(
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
