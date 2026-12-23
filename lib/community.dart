import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'theme.dart';

const _ch = MethodChannel('onair');

/// Device-image upload (part 59) goes through the Worker only: no
/// Cloudinary preset or API key in the app. Contract (full spec in
/// reports/WORKER-SPECS-C.md):
///   POST /community/upload  multipart field "file" (jpg/png/webp/gif,
///        <=8 MB), Authorization: Bearer <Firebase ID token>
///        -> 200 {"url":"https://res.cloudinary.com/..."}
///   401 no/invalid token, 413 too large, 415 not an image, 429 limited.
/// The returned URL must be on a host _media() already trusts, because
/// chat messages carry it as [img]<url> / [gif]<url> like the old app.
const _uploadUrl =
    'https://onair-ai.tausif01729.workers.dev/community/upload';

class CommunityScreen extends StatefulWidget {
  const CommunityScreen({super.key});
  @override
  State<CommunityScreen> createState() => _CommunityState();
}

class _CommunityState extends State<CommunityScreen> {
  final input = TextEditingController();
  Map? user;
  List messages = [];
  String? notice; // last native chatError, shown as a card not only a toast
  bool fromCache = false; // feed below is the last saved snapshot
  String? query; // null = search is closed

  List? _shownCache;
  String _shownKey = '';
  List? _shownSrc;

  List get _shown {
    final q = query?.trim().toLowerCase() ?? '';
    if (q.isEmpty) return messages;
    // Cached: filtering lowercased every message on every build
    // (each incoming snapshot, each keystroke in search).
    // identical(), not identityHashCode: a hash collision with the
    // same length served the previous snapshot's search results.
    final key = q;
    if (_shownKey == key &&
        identical(_shownSrc, messages) &&
        _shownCache != null) {
      return _shownCache!;
    }
    _shownKey = key;
    _shownSrc = messages;
    return _shownCache = [
      for (final m in messages.cast<Map>())
        if (m['del'] != true &&
            '${m['name']} ${m['text']}'.toLowerCase().contains(q))
          m
    ];
  }

  /// Fire-and-forget channel call that can never surface as an
  /// unhandled async error (missing handler, native throw).
  void _fire(String method, [Map<String, dynamic>? args]) {
    _ch.invokeMethod(method, args).catchError((Object _) => null);
  }

  static int _tsOf(Map m) {
    final v = m['ts'];
    // A string ts from another client crashed the cast in build.
    return v is num
        ? (v.isFinite ? v.clamp(0, 8640000000000000).toInt() : 0)
        : int.tryParse('${v ?? ''}') ?? 0;
  }

  /// Built from the loaded messages (newest first).
  void _members() {
    final people = <String, ({String name, int count, int last})>{};
    for (final m in messages.cast<Map>()) {
      if (m['del'] == true) continue;
      final id = '${m['uid']}';
      final old = people[id];
      final int ts = _tsOf(m);
      people[id] = (
        name: old?.name ?? '${m['name'] ?? 'User'}',
        count: (old?.count ?? 0) + 1,
        // Max, not first-seen: snapshot order is not guaranteed,
        // and an out-of-range ts must not reach DateTime below.
        last: ts > (old?.last ?? 0) && ts <= 8640000000000000
            ? ts
            : (old?.last ?? 0),
      );
    }
    // Newest first, as the sheet title promises: insertion order
    // is snapshot order, which is not guaranteed.
    final list = people.values.toList(growable: false)
      ..sort((a, b) => b.last.compareTo(a.last));
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => ConstrainedBox(
        // Cap + no shrinkWrap: shrinkWrap built every member row.
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * .7),
        child: ListView.builder(
        physics: const BouncingScrollPhysics(),
        itemCount: list.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return const ListTile(
                title: Text('Recent members'),
                subtitle: Text('সাম্প্রতিক message থেকে'));
          }
          final p = list[i - 1];
          return ListTile(
            leading: CircleAvatar(
                child: Text(p.name.isEmpty ? '?' : p.name.characters.first)),
            title: Text(p.name),
            subtitle: Text(p.last == 0
                ? ''
                : 'Last message: ${DateTime.fromMillisecondsSinceEpoch(p.last).toString().substring(0, 16)}'),
            trailing: Text('${p.count}'),
          );
        },
        ),
      ),
    );
  }

  // The shell tab and the Home-pushed route can both be alive; they
  // share one channel handler and one Firestore listener. The old
  // per-state handler meant closing either copy killed the other.
  static final _live = <_CommunityState>{};
  bool uploading = false;

  static void _dispatch(MethodCall call) {
    for (final state in _live.toList()) {
      if (!state.mounted) continue;
      if (call.method == 'chatUser') {
        final a = call.arguments;
        state.setState(() => state.user = a is Map ? a : null);
      } else if (call.method == 'chatMessages') {
        final a = call.arguments;
        // Filter non-Map rows once here: _shown/_members/_item cast
        // every element to Map and one bad row crashed the screen.
        state.setState(() {
          if (a is! List) {
            state.messages = [];
            return;
          }
          // Duplicate ids crashed the keyed list (duplicate
          // ValueKey); cap a runaway snapshot.
          final seen = <String>{};
          state.messages = [
            for (final e in a.take(1000))
              if (e is Map &&
                  seen.add('${e['id'] ?? '${e['ts']}-${e['uid']}-${e['text']}'}'))
                e
          ];
          state.fromCache = false;
          state.notice = null;
          // Save the snapshot so the feed still renders signed-out
          // / offline / before Firebase config exists.
          setPref(
              'communityCache',
              jsonEncode([
                for (final e in state.messages.take(150))
                  {
                    for (final k in ['id', 'uid', 'name', 'text', 'del', 'ts'])
                      if ((e as Map)[k] is num ||
                          e[k] is String ||
                          e[k] is bool)
                        k: e[k]
                  }
              ]));
        });
      } else if (call.method == 'chatError') {
        // Keep it on screen as a card: a one-time toast over a
        // black page read as "Community is broken/empty".
        state.setState(() => state.notice = '${call.arguments}');
        if (state == _live.where((s) => s.mounted).firstOrNull) {
          ScaffoldMessenger.of(state.context)
              .showSnackBar(SnackBar(content: Text('${call.arguments}')));
        }
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _live.add(this);
    // Local composer draft (59): leaving the tab / app restart used
    // to eat a half-typed post. Restored only into an empty box, so
    // a second live copy never overwrites typing in the first.
    getPref('communityDraft').then((String? v) {
      if (mounted && v != null && v.isNotEmpty && input.text.isEmpty) {
        input.text = v;
        _draftEdited = false; // restore is not this copy typing
        _draftTimer?.cancel();
        setState(() {});
      }
    });
    getPref('communityCache').then((String? v) {
      if (!mounted || v == null || messages.isNotEmpty) return;
      try {
        final cached = [
          for (final e in jsonDecode(v) as List)
            if (e is Map) e
        ];
        if (cached.isNotEmpty && messages.isEmpty) {
          setState(() {
            messages = cached;
            fromCache = true;
          });
        }
      } catch (_) {}
    });
    input.addListener(_saveDraft);
    _ch.setMethodCallHandler((call) async => _dispatch(call));
    // Always: native start() re-pushes the user and a fresh snapshot,
    // so a second copy does not sit empty; it replaces its own
    // listener, and chatStop still waits for the last copy to close.
    _fire('chatStart');
  }

  Timer? _draftTimer;
  bool _draftEdited = false;
  void _saveDraft() {
    _draftEdited = true;
    // Debounced: a bridge+prefs write per keystroke is waste.
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 500),
        () => setPref('communityDraft', input.text));
  }

  @override
  void dispose() {
    _draftTimer?.cancel();
    // Only the copy that actually typed: closing the pushed copy
    // (empty box) used to overwrite the tab copy's draft.
    if (_draftEdited) setPref('communityDraft', input.text);
    input.removeListener(_saveDraft);
    _live.remove(this);
    if (_live.isEmpty) {
      _ch.setMethodCallHandler(null);
      _fire('chatStop');
    }
    input.dispose();
    super.dispose();
  }

  Future<void> _sendMedia(String kind) async {
    var text = '';
    final url = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(kind == 'gif' ? 'Send a GIF link' : 'Send an image link'),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          style: TextStyle(color: Theme.of(context).colorScheme.onSurface),
          decoration: const InputDecoration(hintText: 'https://…'),
          onChanged: (v) => text = v.trim(),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(d, text),
              child: const Text('Send')),
        ],
      ),
    );
    if (url == null || url.isEmpty || !mounted) return;
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (url.length > 490) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Link অনেক লম্বা, ছোট link দিন')));
      return;
    }
    // https only: _media() renders https links, an http link would be
    // sent but shown as plain text to everyone.
    if (uri?.scheme != 'https' ||
        uri!.userInfo.isNotEmpty ||
        url.contains(RegExp(r'\s')) ||
        !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com'))) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('শুধু GIPHY / Cloudinary link চলবে')));
      return;
    }
    _fire('chatSend', {'value': '[$kind]$url'});
  }

  /// Pick a picture from the phone and upload it via the Worker.
  /// The existing openFile bridge copies the pick into app storage
  /// (its name/extension is lost), so the type is read from the file's
  /// magic bytes, never from a name.
  bool _picking = false;

  Future<void> _sendFromPhone() async {
    // uploading is set only after preview: double-tap opened two
    // pickers and could upload two images.
    if (uploading || _picking) return;
    _picking = true;
    try {
      await _sendFromPhoneInner();
    } finally {
      _picking = false;
    }
  }

  Future<void> _sendFromPhoneInner() async {
    String? path;
    try {
      path = await _ch.invokeMethod<String>('openFile');
    } catch (_) {
      // No native handler / picker throw was an unhandled async
      // error out of the tap; say so instead.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('ছবি বাছা গেল না, আবার চেষ্টা করুন')));
      }
      return;
    }
    if (path == null) return;
    final file = File(path);
    // The openFile copy is ours alone: delete it on every exit
    // (reject, cancel, upload done/failed), never leak it in storage.
    Future<void> drop() async {
      try {
        await file.delete();
      } catch (_) {}
    }

    if (!mounted) {
      await drop();
      return;
    }
    final size = await file.length().catchError((_) => 0);
    if (!mounted) {
      await drop();
      return;
    }
    if (size == 0 || size > 8 * 1024 * 1024) {
      await drop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('ছবি 8 MB-এর মধ্যে হতে হবে')));
      return;
    }
    final head = await file.openRead(0, 12).first.catchError((_) => <int>[]);
    String? type;
    if (head.length >= 3 &&
        head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF) {
      type = 'image/jpeg';
    } else if (head.length >= 8 &&
        head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E &&
        head[3] == 0x47 && head[4] == 0x0D && head[5] == 0x0A &&
        head[6] == 0x1A && head[7] == 0x0A) {
      type = 'image/png';
    } else if (head.length >= 6 &&
        (String.fromCharCodes(head.take(6)) == 'GIF87a' ||
            String.fromCharCodes(head.take(6)) == 'GIF89a')) {
      type = 'image/gif';
    } else if (head.length >= 12 &&
        String.fromCharCodes(head.take(4)) == 'RIFF' &&
        String.fromCharCodes(head.skip(8).take(4)) == 'WEBP') {
      type = 'image/webp';
    }
    if (type == null || !mounted) {
      await drop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('শুধু JPG / PNG / WebP / GIF ছবি চলবে')));
      return;
    }
    // Preview + confirm (59): a wrong pick uploaded straight to the
    // public feed with no chance to cancel.
    if (!mounted) {
      await drop(); // was the one exit that leaked the picked copy
      return;
    }
    final bool? go = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('এই ছবি পাঠাবেন?'),
        content: Image.file(file,
            height: 220,
            cacheWidth: 720,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) =>
                const Text('ছবি preview হলো না')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: const Text('না')),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: const Text('পাঠান')),
        ],
      ),
    );
    if (go != true || !mounted) {
      await drop();
      return;
    }
    setState(() => uploading = true);
    try {
      // Firebase ID token from the native side when that bridge exists;
      // the Worker rejects unauthenticated uploads (see spec).
      String? token;
      try {
        token = await _ch.invokeMethod<String>('chatToken');
      } catch (_) {}
      // Worker rejects anonymous uploads (spec): say so now instead of
      // uploading 8 MB to a certain 401.
      if (token == null || token.isEmpty) {
        throw const HttpException('sign-in required for upload');
      }
      final ext = type.split('/').last.replaceAll('jpeg', 'jpg');
      for (var attempt = 0;; attempt++) {
        final boundary =
            'onair-${DateTime.now().microsecondsSinceEpoch}';
        final head = utf8.encode('--$boundary\r\n'
            'Content-Disposition: form-data; name="file"; '
            'filename="image.$ext"\r\nContent-Type: $type\r\n\r\n');
        final tail = utf8.encode('\r\n--$boundary--\r\n');
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15);
        try {
          final req = await client.postUrl(Uri.parse(_uploadUrl));
          // Bearer token + image must not follow a redirect.
          req.followRedirects = false;
          req.headers.set('content-type',
              'multipart/form-data; boundary=$boundary');
          req.headers.set('authorization', 'Bearer $token');
          // Known length, not chunked: Workers/multipart parsers that
          // reject chunked bodies no longer fail the upload.
          req.contentLength = head.length + size + tail.length;
          req.add(head);
          await req.addStream(file.openRead());
          req.add(tail);
          final res = await req.close().timeout(const Duration(seconds: 60));
          // Bounded: the reply is one small JSON, never megabytes.
          final buf = StringBuffer();
          var replyBytes = 0;
          await for (final chunk in res
              .transform(utf8.decoder)
              .timeout(const Duration(seconds: 30))) {
            buf.write(chunk);
            replyBytes += utf8.encode(chunk).length;
            if (replyBytes > 65536) {
              throw const HttpException('upload reply too large');
            }
          }
          final body = buf.toString();
          // One retry on rate-limit / storage hiccup, never on 4xx auth.
          if ((res.statusCode == 429 || res.statusCode == 502) &&
              attempt == 0) {
            await Future<void>.delayed(const Duration(seconds: 2));
            continue;
          }
          if (res.statusCode != 200) {
            throw HttpException('upload ${res.statusCode}');
          }
          final url = '${(jsonDecode(body) as Map)['url'] ?? ''}';
          final uri = Uri.tryParse(url);
          final host = uri?.host ?? '';
          // Same checks as a pasted link: whitespace/userInfo in
          // the reply URL broke the [img] tag for everyone.
          if (!url.startsWith('https://') ||
              uri == null ||
              uri.userInfo.isNotEmpty ||
              url.contains(RegExp(r'\s')) ||
              !(host == 'res.cloudinary.com' ||
                  host.endsWith('.giphy.com')) ||
              url.length > 490) {
            throw const HttpException('upload url');
          }
          _fire('chatSend',
              {'value': '[${type == 'image/gif' ? 'gif' : 'img'}]$url'});
          break;
        } finally {
          client.close();
        }
      }
    } catch (e) {
      if (mounted) {
        final s = '$e';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(s.contains('upload 404')
                ? 'ছবি upload Worker route এখনো live হয়নি। '
                    'Image link দিয়ে পাঠানো যাবে।'
                : s.contains('sign-in required') || s.contains('upload 401')
                    ? 'ছবি upload-এর জন্য sign-in লাগবে।'
                    : s.contains('upload 429')
                        ? 'Upload limit শেষ। একটু পরে চেষ্টা করুন।'
                        : 'ছবি upload হলো না। আবার চেষ্টা করুন')));
      }
    } finally {
      await drop();
      if (mounted) setState(() => uploading = false);
    }
  }

  void _attach() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Phone থেকে ছবি'),
            onTap: () {
              Navigator.pop(sheet);
              _sendFromPhone();
            },
          ),
          ListTile(
            leading: const Icon(Icons.link),
            title: const Text('Image link'),
            onTap: () {
              Navigator.pop(sheet);
              _sendMedia('img');
            },
          ),
          ListTile(
            leading: const Icon(Icons.gif_box_outlined),
            title: const Text('GIF link'),
            onTap: () {
              Navigator.pop(sheet);
              _sendMedia('gif');
            },
          ),
        ]),
      ),
    );
  }

  bool _sending = false;

  Future<void> _send() async {
    // Input clears only after native accepts, so a double-tap (or
    // Enter + tap) before that posted the same message twice.
    if (_sending) return;
    final text = input.text.trim();
    if (text.isEmpty) return;
    if (text.length > 500) {
      // Native chat truncates at 500; say so instead of silently cutting.
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Message 500 অক্ষরের মধ্যে রাখুন')));
      return;
    }
    _sending = true;
    try {
      await _ch.invokeMethod('chatSend', {'value': text});
      // Clear only after native accepts: a failed send used to eat
      // the typed message with no error shown.
      if (input.text.trim() == text) input.clear();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Message পাঠানো গেল না, আবার চেষ্টা করুন')));
      }
    } finally {
      _sending = false;
    }
  }

  Future<void> _profile() async {
    if (user == null) return;
    final name = TextEditingController(
        text: user!['name'] is String ? user!['name'] as String : '');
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
    if (action == 'out') _fire('chatSignOut');
    if (action == 'save' && name.text.trim().isNotEmpty) {
      _fire('chatRename', {'value': name.text.trim()});
    }
    // Dialog exit animation still rebuilds the TextField after the
    // future completes; disposing now crashed it.
    Future<void>.delayed(const Duration(milliseconds: 400), name.dispose);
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
    if (yes == true && m['id'] != null) {
      _fire('chatDelete', {'value': m['id']});
    }
  }

  /// Picture, GIF, sticker or video link, from the same hosts the old app used.
  static final _mediaRe =
      RegExp(r'^\[(img|gif|sticker|vid)\](https://\S+)$');

  (String, String)? _media(String text) {
    final m = _mediaRe.firstMatch(text);
    final uri = Uri.tryParse(m?.group(2) ?? '');
    final host = uri?.host ?? '';
    if (m == null ||
        uri == null ||
        uri.userInfo.isNotEmpty ||
        !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com'))) {
      return null;
    }
    return (m.group(1)!, m.group(2)!);
  }

  void _view(String url) => showDialog<void>(
        context: context,
        builder: (d) => GestureDetector(
          onTap: () => Navigator.pop(d),
          child: InteractiveViewer(
            child: Image.network(url,
                cacheWidth: 1080,
                errorBuilder: (_, __, ___) => const Center(
                    child: Text('ছবি আনা গেল না',
                        style: TextStyle(color: Colors.white))))),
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
    final w = kind == 'sticker'
        ? 130.0
        : math.min(230.0, MediaQuery.sizeOf(context).width * .62);
    return GestureDetector(
      onTap: () => _view(url),
      onLongPress: () => _delete(m),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Image.network(url,
            width: w,
            // Decode near display size, not full resolution: scroll stays smooth.
            cacheWidth: (w * MediaQuery.devicePixelRatioOf(context))
                .round()
                .clamp(200, 720),
            loadingBuilder: (_, child, progress) => progress == null
                ? child
                : SizedBox(
                    width: w,
                    height: w * .75,
                    child: const Center(
                        child: CircularProgressIndicator(strokeWidth: 2))),
            errorBuilder: (_, __, ___) =>
                Text('ছবি আনা গেল না', style: TextStyle(color: color))),
      ),
    );
  }

  DateTime? _time(Map m) {
    final ts = _tsOf(m);
    // A corrupt/future-unit ts (µs/ns written by another client)
    // outside DateTime's range threw RangeError in build.
    if (ts <= 0 || ts > 8640000000000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(ts);
  }

  Widget _bubble(Map m, ColorScheme c) {
    // uid missing on both sides made strangers' messages "mine".
    final mine = m['uid'] != null &&
        '${m['uid']}'.isNotEmpty &&
        m['uid'] == user?['uid'];
    final color = mine ? c.surface : c.onSurface;
    final t = _time(m);
    final name = '${m['name'] ?? 'User'}';
    final bubble = GestureDetector(
      onLongPress: () => _delete(m),
      child: Container(
        constraints:
            BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .78),
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
        decoration: BoxDecoration(
            // Own = solid white/off-white, other = dark glass (screenshots).
            color: mine
                ? c.onSurface
                : c.onSurface.withValues(alpha: .13),
            border: Border.all(
                color: c.onSurface.withValues(alpha: mine ? .0 : .18)),
            borderRadius: BorderRadius.circular(24)),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _content(m, color),
              if (t != null)
                Align(
                  alignment: Alignment.centerRight,
                  child: Text(TimeOfDay.fromDateTime(t).format(context),
                      style: TextStyle(
                          fontSize: 11,
                          color: color.withValues(alpha: .55))),
                ),
            ]),
      ),
    );
    if (mine) {
      return Align(alignment: Alignment.centerRight, child: bubble);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(left: 52, top: 8, bottom: 2),
        child: Text(name,
            style: TextStyle(
                fontWeight: FontWeight.w700, color: c.onSurfaceVariant)),
      ),
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        CircleAvatar(
          radius: 20,
          backgroundColor: c.onSurface.withValues(alpha: .12),
          child: Text(name.isEmpty ? '?' : name.characters.first,
              style: TextStyle(color: c.onSurface)),
        ),
        const SizedBox(width: 8),
        Flexible(child: bubble),
      ]),
    ]);
  }

  /// A date pill is shown above the first message of each day.
  Widget _item(List list, int i, ColorScheme c) {
    final m = list[i] as Map;
    final t = _time(m);
    final older = i + 1 < list.length ? _time(list[i + 1] as Map) : null;
    final newDay = t != null && (older == null || !DateUtils.isSameDay(t, older));
    return RepaintBoundary(
      // Keyed by message id: a new message shifts every index in the
      // reversed list, and unkeyed bubbles all rebuilt/re-imaged.
      key: ValueKey('m:${m['id'] ?? '$i-${m['ts']}-${m['uid']}'}'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (newDay)
          Center(
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 10),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              decoration: BoxDecoration(
                color: c.onSurface.withValues(alpha: .10),
                border: Border.all(color: c.onSurface.withValues(alpha: .16)),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                  MaterialLocalizations.of(context).formatMediumDate(t),
                  style:
                      TextStyle(fontSize: 12, color: c.onSurfaceVariant)),
            ),
          ),
        _bubble(m, c),
      ]),
    );
  }

  Widget _circle(IconData icon, String tip, VoidCallback onTap) {
    final c = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: tip,
      onPressed: onTap,
      icon: Icon(icon, color: c.onSurface),
      style: IconButton.styleFrom(
        backgroundColor: c.onSurface.withValues(alpha: .08),
        side: BorderSide(color: c.onSurface.withValues(alpha: .18)),
        shape: const CircleBorder(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final shown = _shown; // once per build, not once per row
    return Scaffold(
      body: SafeArea(
        child: Column(children: [
          // Floating pill header, like the community screenshots.
          Container(
            margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: c.onSurface.withValues(alpha: .06),
              border:
                  Border.all(color: c.onSurface.withValues(alpha: .16)),
              borderRadius: BorderRadius.circular(36),
            ),
            child: Row(children: [
              // No dead back button on the shell tab (nothing to pop).
              if (Navigator.canPop(context)) ...[
                _circle(Icons.arrow_back, 'Back',
                    () => Navigator.maybePop(context)),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: GestureDetector(
                  onTap: user == null ? null : _profile,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Community',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w800)),
                        Text('Onair community',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12, color: c.onSurfaceVariant)),
                      ]),
                ),
              ),
              if (user != null) ...[
                _circle(
                    query == null ? Icons.search : Icons.search_off,
                    'Search',
                    () => setState(
                        () => query = query == null ? '' : null)),
                const SizedBox(width: 6),
                _circle(Icons.people_outline, 'Members', _members),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: () => _fire('chatSignOut'),
                  child: const Text('Sign out'),
                ),
              ],
            ]),
          ),
          if (user == null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: Glass(
                child: Column(children: [
                  const Icon(Icons.forum_outlined, size: 40),
                  const SizedBox(height: 8),
                  const Text('Onair Community',
                      style: TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 6),
                  Text(
                      notice ??
                          'Message পড়তে ও লিখতে Google sign-in লাগবে।',
                      textAlign: TextAlign.center),
                  if (fromCache) ...[
                    const SizedBox(height: 6),
                    const Text('নিচে আগের saved message দেখাচ্ছে।',
                        style: TextStyle(fontSize: 12)),
                  ],
                  const SizedBox(height: 14),
                  FilledButton.icon(
                      onPressed: () => _fire('chatSignIn'),
                      icon: const Icon(Icons.login),
                      label: const Text('Google দিয়ে Sign in')),
                  TextButton(
                      onPressed: () => _fire('chatStart'),
                      child: const Text('আবার চেষ্টা করুন')),
                ]),
              ),
            ),
            Expanded(
              child: messages.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                            'Sign-in হলে এখানে সবার message দেখাবে।',
                            textAlign: TextAlign.center),
                      ),
                    )
                  : ListView.builder(
                      reverse: true,
                      physics: const BouncingScrollPhysics(),
                      cacheExtent: 400,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                      itemCount: shown.length,
                      itemBuilder: (_, i) => _item(shown, i, c),
                    ),
            ),
          ] else ...[
            if (query != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                child: TextField(
                    autofocus: true,
                    style: TextStyle(color: c.onSurface),
                    onChanged: (v) => setState(() => query = v),
                    decoration:
                        const InputDecoration(hintText: 'Search in chat')),
              ),
            Expanded(
              child: ListView.builder(
                reverse: true,
                physics: const BouncingScrollPhysics(),
                cacheExtent: 400,
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                itemCount: shown.length,
                itemBuilder: (_, i) => _item(shown, i, c),
              ),
            ),
            // Pill message bar: + , Write a message, GIF, send.
            Container(
              margin: const EdgeInsets.fromLTRB(10, 4, 10, 10),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              decoration: BoxDecoration(
                color: c.onSurface.withValues(alpha: .06),
                border:
                    Border.all(color: c.onSurface.withValues(alpha: .16)),
                borderRadius: BorderRadius.circular(36),
              ),
              child: Row(children: [
                uploading
                    ? const Padding(
                        padding: EdgeInsets.all(10),
                        child: SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                                strokeWidth: 2)))
                    : _circle(Icons.add, 'Send image', _attach),
                Expanded(
                  child: TextField(
                    controller: input,
                    style: TextStyle(color: c.onSurface),
                    onSubmitted: (_) => _send(),
                    decoration: const InputDecoration(
                      hintText: 'Write a message',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ),
                OutlinedButton(
                  onPressed: () => _sendMedia('gif'),
                  child: const Text('GIF'),
                ),
                const SizedBox(width: 6),
                // Live 500-char counter: over-limit was only told
                // after tapping Send.
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: input,
                  builder: (_, v, __) => v.text.isEmpty
                      ? const SizedBox.shrink()
                      : Text('${v.text.length}/500',
                          style: TextStyle(
                              fontSize: 11,
                              color: v.text.length > 500
                                  ? Colors.red
                                  : c.onSurfaceVariant)),
                ),
                const SizedBox(width: 4),
                IconButton.filled(
                  tooltip: 'Send',
                  onPressed: _send,
                  icon: const Icon(Icons.send),
                ),
              ]),
            ),
          ],
        ]),
      ),
    );
  }
}
