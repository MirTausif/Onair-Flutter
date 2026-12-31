import 'dart:async';
import 'net_image.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'i18n.dart';
import 'theme.dart';
import 'voice_input.dart';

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
const _uploadUrl = 'https://onair-ai.tausif01729.workers.dev/community/upload';

class CommunityScreen extends StatefulWidget {
  const CommunityScreen({super.key});
  @override
  State<CommunityScreen> createState() => _CommunityState();
}

class _CommunityState extends State<CommunityScreen> {
  final input = TextEditingController();
  final _gifCtl = TextEditingController();
  final _chatSearchCtl = TextEditingController();
  // Own messenger: the root messenger only presents snackbars on
  // the ROOT (shell) scaffold, so they landed on top of this
  // screen's composer. With a local messenger the snackbar sits
  // above this scaffold's bottomNavigationBar (the composer).
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  void _showSnack(SnackBar bar) =>
      _messenger.currentState?.showSnackBar(bar);
  Map? user;
  List messages = [];
  Map<String, String> blocked = {}; // uid -> name, kept on this phone
  String _l(String bn, String en) => language.value == 'bn' ? bn : en;

  Future<void> _loadBlocked() async {
    try {
      final m = jsonDecode(await getPref('blockedUsers') ?? '{}') as Map;
      if (mounted) {
        setState(() => blocked = {for (final e in m.entries) '${e.key}': '${e.value}'});
      }
    } catch (_) {}
  }

  void _setBlocked(Map<String, String> next) {
    setState(() {
      blocked = next;
      _shownCache = null;
    });
    setPref('blockedUsers', jsonEncode(next));
  }
  String? notice; // last native chatError, shown as a card not only a toast

  /// Native chatError text can be Bangla; English/Japanese mode
  /// must not show it (screenshot: Bangla Firebase text in English
  /// mode). Bangla mode keeps the native text as-is.
  String? get _noticeShown {
    final n = notice;
    if (n == null) return null;
    if (language.value != 'bn' &&
        RegExp(r'[\u0980-\u09FF]').hasMatch(n)) {
      return tr('Community is not available yet (Firebase is not configured).');
    }
    return n;
  }
  bool fromCache = false; // feed below is the last saved snapshot
  String? query; // null = search is closed
  Map polls = {}; // pollId -> {q, opts, votes} from native chatPolls
  List pins = []; // [{id,name,text}] from native chatPins
  int banUntil = 0; // own bans/{uid} record, ms epoch
  bool banBlock = false;
  bool get _banned =>
      banBlock || banUntil > DateTime.now().millisecondsSinceEpoch;

  List? _shownCache;
  String _shownKey = '';
  List? _shownSrc;

  List get _shown {
    final q = query?.trim().toLowerCase() ?? '';
    if (q.isEmpty) {
      if (blocked.isEmpty) return messages;
      return [
        for (final m in messages.cast<Map>())
          if (!blocked.containsKey('${m['uid']}')) m
      ];
    }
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
            !blocked.containsKey('${m['uid']}') &&
            '${m['name']} ${m['text']}'.toLowerCase().contains(q))
          m
    ];
  }

  /// Fire-and-forget channel call that can never surface as an
  /// unhandled async error (missing handler, native throw).
  void _fire(String method, [Map<String, dynamic>? args]) {
    _ch.invokeMethod(method, args).catchError((Object _) => null);
  }

  bool _authBusy = false;

  /// Community sign-in is the app sign-in (bridge): success sets
  /// authMode 'google' + name/email/avatar and the admin gate
  /// follows the allowlist. The old fire-and-forget native sign-in
  /// left Dart in guest mode behind a live native session, which
  /// showed admin controls to a "guest" and lost the login on
  /// restart (guest load signs the native session out).
  Future<void> _signIn() async {
    if (_authBusy) return;
    _authBusy = true;
    final String code = await signInWithGoogle();
    _authBusy = false;
    if (!mounted || code == 'cancelled' || code == 'busy') return;
    if (code == 'ok') {
      // Re-push the native user now that authMode is google, so
      // the local admin verdict above is recomputed in-mode.
      _fire('chatStart');
      setState(() => notice = null);
      return;
    }
    final bool notConfigured = code.startsWith('not_configured');
    final String detail =
        code.contains(':') ? code.split(':').skip(1).join(':') : '';
    setState(() => notice = tr(notConfigured
            ? 'Google login is not available yet'
            : 'Could not load. Try again') +
        (detail.isEmpty ? '' : ' ($detail)'));
  }

  /// Community sign-out drops to guest (app stays open, native
  /// session out, admin off) instead of leaving a google profile
  /// with no session. Settings > Profile sign-out goes to login.
  Future<void> _signOut() async {
    if (_authBusy) return;
    _authBusy = true;
    await becomeGuest();
    _authBusy = false;
    if (mounted) {
      setState(() {
        user = null;
        banUntil = 0;
        banBlock = false;
      });
    }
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
          addAutomaticKeepAlives: false,
          physics: const BouncingScrollPhysics(),
          itemCount: list.length + 1,
          itemBuilder: (_, i) {
            if (i == 0) {
              return ListTile(
                  title: Text(tr('Recent members')),
                  subtitle: Text(tr('From recent messages')));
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
        // Never trust the native 'admin' flag alone in Dart: the
        // local user is admin only for a verified allowlist email
        // in google mode (bridge adminEmails, same two emails as
        // Chat.kt). A guest / other signed-in user gets no admin
        // menu, pin, ban or poll controls here either.
        final bool adm = a is Map &&
            a['admin'] == true &&
            a['emailVerified'] == true &&
            authMode.value == 'google' &&
            isAdminEmail('${a['email'] ?? ''}');
        state.setState(() => state.user =
            a is Map ? {...a, 'admin': adm} : null);
        // Same reconciliation as the bridge handler (this handler
        // replaces it while Community is open): profile sync,
        // downgrade on native sign-out, admin gate. The old code
        // only flipped adminVerified, so a Community sign-out left
        // a google profile with no session behind it.
        applyChatUserState(a is Map
            ? <String, dynamic>{
                'configured': true,
                'user': true,
                'admin': a['admin'] == true,
                'emailVerified': a['emailVerified'] == true,
                'name': a['name'],
                'email': a['email'],
                'photo': a['photo'],
              }
            : const <String, dynamic>{
                'configured': true,
                'user': false,
                'admin': false,
              });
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
                  seen.add(
                      '${e['id'] ?? '${e['ts']}-${e['uid']}-${e['text']}'}'))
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
                    for (final k in [
                      'id',
                      'uid',
                      'name',
                      'text',
                      'del',
                      'ts',
                      'gold',
                      'adm'
                    ])
                      if ((e as Map)[k] is num ||
                          e[k] is String ||
                          e[k] is bool)
                        k: e[k]
                  }
              ]));
        });
      } else if (call.method == 'chatPolls') {
        // Native (when Chat.kt grows it) pushes poll docs like the
        // old app's chatPolls: a Map, or a JSON string of one.
        final a = call.arguments;
        Map? decoded;
        try {
          decoded = a is Map
              ? a
              : a is String
                  ? jsonDecode(a) as Map?
                  : null;
        } catch (_) {}
        if (decoded != null) {
          state.setState(() => state.polls = decoded!);
        }
      } else if (call.method == 'chatPins') {
        final a = call.arguments;
        if (a is List) state.setState(() => state.pins = a);
      } else if (call.method == 'chatBan') {
        final a = call.arguments;
        if (a is Map) {
          state.setState(() {
            state.banUntil = a['until'] is num
                ? (a['until'] as num).toInt()
                : int.tryParse('${a['until'] ?? 0}') ?? 0;
            state.banBlock = a['block'] == true;
          });
        }
      } else if (call.method == 'sharedSitesPush') {
        applySharedSites(call.arguments);
      } else if (call.method == 'hidesPush') {
        applyHides(call.arguments);
      } else if (call.method == 'chatError') {
        // Keep it on screen as a card: a one-time toast over a
        // black page read as "Community is broken/empty".
        state.setState(() => state.notice = '${call.arguments}');
        if (state == _live.where((s) => s.mounted).firstOrNull) {
          state._showSnack(
              SnackBar(content: Text(state._noticeShown ?? '')));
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
    _loadBlocked();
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
    _gifCtl.dispose();
    _chatSearchCtl.dispose();
    _live.remove(this);
    if (_live.isEmpty) {
      // Restore the bridge handler so sharedSites/hides pushes
      // keep landing after Community closes.
      installBridgeHandler();
      _fire('chatStop');
    }
    input.dispose();
    super.dispose();
  }

  Future<void> _sendMedia(String kind) async {
    if (_blocked()) return;
    var text = '';
    final url = await showGlassDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr(kind == 'gif' ? 'Send a GIF link' : 'Send an image link')),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          style: TextStyle(color: Theme.of(context).colorScheme.onSurface),
          decoration: const InputDecoration(hintText: 'https://…'),
          onChanged: (v) => text = v.trim(),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: Text(tr('Cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, text),
              child: Text(tr('Send'))),
        ],
      ),
    );
    if (url == null || url.isEmpty || !mounted) return;
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    if (url.length > 490) {
      _showSnack(
          SnackBar(content: Text(tr('Link is too long, give a shorter link'))));
      return;
    }
    // https only: _media() renders https links, an http link would be
    // sent but shown as plain text to everyone.
    if (uri?.scheme != 'https' ||
        uri!.userInfo.isNotEmpty ||
        url.contains(RegExp(r'\s')) ||
        !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com'))) {
      _showSnack(
          SnackBar(content: Text(tr('Only GIPHY / Cloudinary links work'))));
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
        _showSnack(
            SnackBar(content: Text(tr('Could not pick an image, try again'))));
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
      _showSnack(
          SnackBar(content: Text(tr('Image must be within 8 MB'))));
      return;
    }
    final head = await file.openRead(0, 12).first.catchError((_) => <int>[]);
    String? type;
    if (head.length >= 3 &&
        head[0] == 0xFF &&
        head[1] == 0xD8 &&
        head[2] == 0xFF) {
      type = 'image/jpeg';
    } else if (head.length >= 8 &&
        head[0] == 0x89 &&
        head[1] == 0x50 &&
        head[2] == 0x4E &&
        head[3] == 0x47 &&
        head[4] == 0x0D &&
        head[5] == 0x0A &&
        head[6] == 0x1A &&
        head[7] == 0x0A) {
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
      _showSnack(SnackBar(
          content: Text(tr('Only JPG / PNG / WebP / GIF images work'))));
      return;
    }
    // Preview + confirm (59): a wrong pick uploaded straight to the
    // public feed with no chance to cancel.
    if (!mounted) {
      await drop(); // was the one exit that leaked the picked copy
      return;
    }
    final bool? go = await showGlassDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Send this image?')),
        content: Image.file(file,
            height: 220,
            cacheWidth: 720,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Text(tr('Image preview failed'))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Send'))),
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
        final boundary = 'onair-${DateTime.now().microsecondsSinceEpoch}';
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
          req.headers
              .set('content-type', 'multipart/form-data; boundary=$boundary');
          req.headers.set('authorization', 'Bearer $token');
          (await appCheckHeaders(_uploadUrl)).forEach(req.headers.set);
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
              !(host == 'res.cloudinary.com' || host.endsWith('.giphy.com')) ||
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
        _showSnack(SnackBar(
            content: Text(tr(s.contains('upload 404')
                ? 'Image upload route is not live yet. You can send an image link instead.'
                : s.contains('sign-in required') || s.contains('upload 401')
                    ? 'Sign in to upload images.'
                    : s.contains('upload 429')
                        ? 'Upload limit reached. Try again later.'
                        : 'Image upload failed. Try again.'))));
      }
    } finally {
      await drop();
      if (mounted) setState(() => uploading = false);
    }
  }


  /// Voice message (TinyASR era): record AAC on the phone, upload
  /// through the same Worker route as images, send as [voice]<url>.
  /// The Worker must accept audio/mp4 (<=8 MB) for this to land;
  /// until then the failure is shown honestly, nothing fake-sent.
  Future<void> _sendVoiceNote() async {
    if (_blocked() || uploading) return;
    final note = await showVoiceNoteRecorder(context);
    if (note == null || !mounted) return;
    final file = File(note.path);
    Future<void> drop() async {
      try {
        await file.delete();
      } catch (_) {}
    }

    final size = await file.length().catchError((_) => 0);
    if (size == 0 || size > 8 * 1024 * 1024) {
      await drop();
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Voice message failed. Try again.'))));
      }
      return;
    }
    setState(() => uploading = true);
    try {
      String? token;
      try {
        token = await _ch.invokeMethod<String>('chatToken');
      } catch (_) {}
      if (token == null || token.isEmpty) {
        throw const HttpException('sign-in required for upload');
      }
      final boundary = 'onair-${DateTime.now().microsecondsSinceEpoch}';
      final head = utf8.encode('--$boundary\r\n'
          'Content-Disposition: form-data; name="file"; '
          'filename="voice.m4a"\r\nContent-Type: audio/mp4\r\n\r\n');
      final tail = utf8.encode('\r\n--$boundary--\r\n');
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await client.postUrl(Uri.parse(_uploadUrl));
        req.followRedirects = false;
        req.headers
            .set('content-type', 'multipart/form-data; boundary=$boundary');
        req.headers.set('authorization', 'Bearer $token');
        (await appCheckHeaders(_uploadUrl)).forEach(req.headers.set);
        req.contentLength = head.length + size + tail.length;
        req.add(head);
        await req.addStream(file.openRead());
        req.add(tail);
        final res = await req.close().timeout(const Duration(seconds: 60));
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
        if (res.statusCode != 200) {
          throw HttpException('upload ${res.statusCode}');
        }
        final url = '${(jsonDecode(buf.toString()) as Map)['url'] ?? ''}';
        final uri = Uri.tryParse(url);
        final host = uri?.host ?? '';
        if (!url.startsWith('https://') ||
            uri == null ||
            uri.userInfo.isNotEmpty ||
            url.contains(RegExp(r'\s')) ||
            host != 'res.cloudinary.com' ||
            url.length > 490) {
          throw const HttpException('upload url');
        }
        _fire('chatSend', {'value': '[voice]$url'});
      } finally {
        client.close();
      }
    } catch (e) {
      if (mounted) {
        final msg = '$e';
        _showSnack(SnackBar(
            content: Text(tr(msg.contains('upload 415') ||
                    msg.contains('upload 404')
                ? 'Voice upload is not live yet. Try again later.'
                : msg.contains('sign-in required') ||
                        msg.contains('upload 401')
                    ? 'Sign in to send voice messages.'
                    : 'Voice message failed. Try again.'))));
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
            leading: const Icon(Icons.mic_none_rounded),
            title: Text(tr('Voice message')),
            onTap: () {
              Navigator.pop(sheet);
              _sendVoiceNote();
            },
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: Text(tr('Photo or video')),
            onTap: () {
              Navigator.pop(sheet);
              _sendFromPhone();
            },
          ),
          ListTile(
            leading: const Icon(Icons.link),
            title: Text(tr('Image link')),
            onTap: () {
              Navigator.pop(sheet);
              _sendMedia('img');
            },
          ),
          ListTile(
            leading: const Icon(Icons.gif_box_outlined),
            title: const Text('GIF'),
            onTap: () {
              Navigator.pop(sheet);
              _gifSheet('gif');
            },
          ),
          ListTile(
            leading: const Icon(Icons.sticky_note_2_outlined),
            title: Text(tr('Sticker')),
            onTap: () {
              Navigator.pop(sheet);
              _gifSheet('sticker');
            },
          ),
          ListTile(
            leading: const Icon(Icons.bar_chart),
            title: Text(tr('Poll')),
            onTap: () {
              Navigator.pop(sheet);
              _pollSheet();
            },
          ),
          ListTile(
            leading: const Icon(Icons.link),
            title: Text(tr('GIF link')),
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

  /// Signed out / no Firebase config: UI stays exact and previewable,
  /// but nothing is ever shown as sent. Returns true when blocked.
  bool _blocked() {
    if (user != null && _banned) {
      _showSnack(SnackBar(
          content: Text(tr(
              'You cannot send messages right now. You may be blocked or timed out.'))));
      return true;
    }
    if (user != null) return false;
    _showSnack(SnackBar(
        content: Text(_noticeShown ??
            tr('Google sign-in is needed to send (Firebase is not configured yet). Message was not sent.'))));
    return true;
  }

  Future<void> _send() async {
    // Input clears only after native accepts, so a double-tap (or
    // Enter + tap) before that posted the same message twice.
    if (_sending || _blocked()) return;
    final text = input.text.trim();
    if (text.isEmpty) return;
    if (text.length > 500) {
      // Native chat truncates at 500; say so instead of silently cutting.
      _showSnack(
          SnackBar(content: Text(tr('Keep the message within 500 characters'))));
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
        _showSnack(SnackBar(
            content: Text(tr('Message could not be sent, try again'))));
      }
    } finally {
      _sending = false;
    }
  }

  Future<void> _profile() async {
    if (user == null) return;
    final name = TextEditingController(
        text: user!['name'] is String ? user!['name'] as String : '');
    final action = await showGlassDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Profile')),
        content: TextField(controller: name, maxLength: 40),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, 'blocked'),
              child: Text(_l('ব্লক তালিকা', 'Blocked users'))),
          TextButton(
              onPressed: () => Navigator.pop(d, 'wipe'),
              child: Text(_l('অ্যাকাউন্ট মুছুন', 'Delete account'))),
          TextButton(
              onPressed: () => Navigator.pop(d, 'out'),
              child: Text(tr('Sign out'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, 'save'),
              child: Text(tr('Save'))),
        ],
      ),
    );
    if (action == 'out') _signOut();
    if (action == 'blocked') _blockedList();
    if (action == 'wipe') _deleteAccount();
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
    final yes = await showGlassDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(tr('Delete this message?')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (yes == true && m['id'] != null) {
      _fire('chatDelete', {'value': m['id']});
    }
  }

  /// Report or block someone else's message.
  Future<void> _safetyMenu(Map m) async {
    final a = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (s) => Column(mainAxisSize: MainAxisSize.min, children: [
        if (user != null)
          ListTile(
              leading: const Icon(Icons.flag_outlined),
              title: Text(_l('রিপোর্ট করুন', 'Report message')),
              onTap: () => Navigator.pop(s, 'report')),
        ListTile(
            leading: const Icon(Icons.block),
            title: Text(_l('এই ইউজারকে ব্লক করুন', 'Block this user')),
            onTap: () => Navigator.pop(s, 'block')),
      ]),
    );
    if (a == null || !mounted) return;
    if (a == 'block') {
      _setBlocked({...blocked, '${m['uid']}': '${m['name'] ?? ''}'});
      return;
    }
    bool ok = false;
    try {
      ok = await _ch.invokeMethod<bool>('chatReport', {'value': m['id']}) == true;
    } catch (_) {}
    if (mounted) {
      _showSnack(SnackBar(
          content: Text(ok
              ? _l('রিপোর্ট পাঠানো হয়েছে', 'Report sent')
              : _l('রিপোর্ট যায়নি (আগে করে থাকতে পারেন)', 'Could not report (maybe already reported)'))));
    }
  }

  Future<void> _blockedList() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (s) => ListView(shrinkWrap: true, children: [
        if (blocked.isEmpty)
          ListTile(title: Text(_l('কাউকে ব্লক করা নেই', 'No blocked users'))),
        for (final e in blocked.entries)
          ListTile(
              title: Text(e.value),
              trailing: Text(_l('আনব্লক', 'Unblock')),
              onTap: () {
                Navigator.pop(s);
                _setBlocked({...blocked}..remove(e.key));
              }),
      ]),
    );
  }

  Future<void> _deleteAccount() async {
    final yes = await showGlassDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(_l('অ্যাকাউন্ট মুছবেন?', 'Delete account?')),
        content: Text(_l('আপনার অ্যাকাউন্ট ও চ্যাট মেসেজ স্থায়ীভাবে মুছে যাবে। ফেরত আনা যাবে না।',
            'Your account and chat messages will be permanently deleted.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(tr('No'))),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(tr('Delete'))),
        ],
      ),
    );
    if (yes != true) return;
    bool ok = false;
    try {
      ok = await _ch.invokeMethod<bool>('chatDeleteAccount') == true;
    } catch (_) {}
    if (ok) await _signOut();
    if (mounted) {
      _showSnack(SnackBar(
          content: Text(ok
              ? _l('অ্যাকাউন্ট মুছে ফেলা হয়েছে', 'Account deleted')
              : _l('মোছা যায়নি। আবার চেষ্টা করুন', 'Could not delete. Try again'))));
    }
  }

  /// Long-press: admins get pin/timeout/block (old chat menu),
  /// everyone else keeps the delete-own flow.
  Future<void> _messageMenu(Map m) async {
    if (m['del'] == true) return;
    if (user?['admin'] != true) {
      if (user != null && m['uid'] == user!['uid']) return _delete(m);
      return _safetyMenu(m);
    }
    final pinned = pins.any((e) => e is Map && '${e['id']}' == '${m['id']}');
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
            leading: const Icon(Icons.push_pin_outlined),
            title: Text(tr(pinned ? 'Unpin message' : 'Pin message')),
            onTap: () => Navigator.pop(sheet, 'pin')),
        for (final (label, mins) in const [
          ('Timeout 10 minutes', 10),
          ('Timeout 1 hour', 60),
          ('Timeout 1 day', 1440),
          ('Timeout 7 days', 10080),
        ])
          ListTile(
              leading: const Icon(Icons.timer_outlined),
              title: Text(tr(label)),
              onTap: () => Navigator.pop(sheet, 'ban:$mins')),
        ListTile(
            leading: const Icon(Icons.block),
            title: Text(tr('Block user')),
            onTap: () => Navigator.pop(sheet, 'ban:-1')),
        ListTile(
            leading: const Icon(Icons.lock_open),
            title: Text(tr('Unblock / remove timeout')),
            onTap: () => Navigator.pop(sheet, 'ban:0')),
        ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(tr('Delete message')),
            onTap: () => Navigator.pop(sheet, 'del')),
      ]),
    );
    if (action == null || !mounted) return;
    if (action == 'del') return _delete(m);
    try {
      if (action == 'pin') {
        await _ch.invokeMethod('chatPin', {
          'id': '${m['id']}',
          'name': '${m['name'] ?? ''}',
          'text': '${m['text'] ?? ''}',
          'on': !pinned,
        });
      } else if (action.startsWith('ban:')) {
        await _ch.invokeMethod('chatBan', {
          'uid': '${m['uid'] ?? ''}',
          'name': '${m['name'] ?? ''}',
          'minutes': int.parse(action.substring(4)),
        });
      }
    } catch (_) {
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Could not send the message'))));
      }
    }
  }

  /// Picture, GIF, sticker or video link, from the same hosts the old app used.
  static final _mediaRe = RegExp(r'^\[(img|gif|sticker|vid|voice)\](https://\S+)$');

  (String, String)? _media(String text) {
    final m = _mediaRe.firstMatch(text);
    final uri = Uri.tryParse(m?.group(2) ?? '');
    final host = uri?.host ?? '';
    if (m == null ||
        uri == null ||
        uri.userInfo.isNotEmpty ||
        !(host == 'res.cloudinary.com' ||
            host.endsWith('.giphy.com') ||
            host == 'media.tenor.com' ||
            host == 'c.tenor.com')) {
      return null;
    }
    return (m.group(1)!, m.group(2)!);
  }

  void _view(String url) => showGlassDialog<void>(
        context: context,
        builder: (d) => GestureDetector(
          onTap: () => Navigator.pop(d),
          child: InteractiveViewer(
              child: CachedImage(url,
                  cacheWidth: 1080,
                  errorBuilder: (_, __, ___) => Center(
                      child: Text(tr('Could not load image'),
                          style: const TextStyle(color: Colors.white))))),
        ),
      );

  static final _pollRe = RegExp(r'^\[poll\]([A-Za-z0-9]{10,40})$');

  /// Poll card with result bars (old .cpl/.cpo: bar fills --p%).
  /// [data] is the chatPolls doc {q, opts, votes:{uid:index}} (a
  /// counts list is also accepted); null = not loaded yet.
  /// [previewVote] is local-preview only: it never leaves the phone.
  Widget _pollCard(String id, Map? data, Color color,
      {int? previewVote, void Function(int)? onPreviewVote}) {
    final c = Theme.of(context).colorScheme;
    final opts = [
      for (final o in (data?['opts'] is List ? data!['opts'] as List : [])) '$o'
    ];
    final counts = List<int>.filled(opts.length, 0);
    var total = 0;
    int? myVote = previewVote;
    final votes = data?['votes'];
    if (votes is Map) {
      for (final e in votes.entries) {
        final i = e.value is num ? (e.value as num).toInt() : -1;
        if (i >= 0 && i < counts.length) {
          counts[i]++;
          total++;
          if ('${e.key}' == '${user?['uid']}') myVote = i;
        }
      }
    } else if (votes is List) {
      for (var i = 0; i < votes.length && i < counts.length; i++) {
        if (votes[i] is num) {
          counts[i] = (votes[i] as num).toInt();
          total += counts[i];
        }
      }
    }
    if (previewVote != null &&
        previewVote >= 0 &&
        previewVote < counts.length) {
      counts[previewVote]++;
      total++;
    }
    return Container(
      width: math.min(320.0, MediaQuery.sizeOf(context).width * .78),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: c.onSurface.withValues(alpha: .08),
        border: Border.all(color: c.onSurface.withValues(alpha: .16)),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.bar_chart, size: 18, color: color),
          const SizedBox(width: 6),
          Text(tr('Poll'),
              style: TextStyle(fontWeight: FontWeight.w700, color: color)),
        ]),
        const SizedBox(height: 6),
        if (data == null || opts.isEmpty)
          Text(tr('Loading…'), style: TextStyle(color: color))
        else ...[
          Text('${data['q'] ?? ''}',
              style: TextStyle(fontWeight: FontWeight.w700, color: color)),
          for (var i = 0; i < opts.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () =>
                    onPreviewVote != null ? onPreviewVote(i) : _vote(id, i),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                        color: c.onSurface
                            .withValues(alpha: myVote == i ? .55 : .16)),
                    // Result bar: filled fraction = vote share.
                    gradient: LinearGradient(
                      stops: [
                        total == 0 ? 0 : counts[i] / total,
                        total == 0 ? 0 : counts[i] / total,
                      ],
                      colors: [
                        c.onSurface.withValues(alpha: .22),
                        c.onSurface.withValues(alpha: .05),
                      ],
                    ),
                  ),
                  child: Row(children: [
                    Expanded(
                        child: Text(opts[i], style: TextStyle(color: color))),
                    Text(
                        '${total == 0 ? 0 : (100 * counts[i] / total).round()}%',
                        style: TextStyle(color: color)),
                  ]),
                ),
              ),
            ),
          const SizedBox(height: 6),
          Text(tr('{n} votes').replaceAll('{n}', '$total'),
              style:
                  TextStyle(fontSize: 11, color: color.withValues(alpha: .6))),
        ],
      ]),
    );
  }

  Future<void> _vote(String id, int index) async {
    if (_blocked()) return;
    try {
      // Native chatPollVote writes votes.{uid}; a failure is
      // honestly not counted, never faked locally.
      await _ch.invokeMethod('chatPollVote', {'id': id, 'index': index});
    } catch (_) {
      if (mounted) {
        _showSnack(SnackBar(
            content: Text(tr('Voting is not available yet, vote was not counted.'))));
      }
    }
  }

  /// Poll sheet (old plSheet): Question, Option 1, Option 2,
  /// Add option (max 6), Post (white). Posting needs native
  /// chatPoll + admin + Firebase; without it the sheet shows a
  /// local preview whose bars work (1 vote = 100% / 0%) and says
  /// plainly that nothing was posted.
  void _pollSheet() {
    final question = TextEditingController();
    final options = [TextEditingController(), TextEditingController()];
    int? previewVote;
    var preview = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) {
          final c = Theme.of(sheet).colorScheme;
          final opts = [
            for (final o in options)
              if (o.text.trim().isNotEmpty) o.text.trim()
          ];
          return Padding(
            padding: EdgeInsets.fromLTRB(
                16, 0, 16, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Expanded(
                    child: Text(tr('Poll'),
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.w800))),
                IconButton(
                    tooltip: tr('Close'),
                    onPressed: () => Navigator.pop(sheet),
                    icon: const Icon(Icons.close)),
              ]),
              TextField(
                controller: question,
                maxLength: 200,
                style: TextStyle(color: c.onSurface),
                decoration: InputDecoration(
                    hintText: tr('Question'), counterText: ''),
                onChanged: (_) => setSheet(() => preview = false),
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < options.length; i++) ...[
                TextField(
                  controller: options[i],
                  maxLength: 80,
                  style: TextStyle(color: c.onSurface),
                  decoration: InputDecoration(
                      hintText: tr('Option {n}').replaceAll('{n}', '${i + 1}'), counterText: ''),
                  onChanged: (_) => setSheet(() => preview = false),
                ),
                const SizedBox(height: 8),
              ],
              if (options.length < 6)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () =>
                        setSheet(() => options.add(TextEditingController())),
                    child: Text(tr('Add option')),
                  ),
                ),
              if (preview) ...[
                const SizedBox(height: 8),
                _pollCard(
                  'preview',
                  {'q': question.text.trim(), 'opts': opts, 'votes': {}},
                  c.onSurface,
                  previewVote: previewVote,
                  onPreviewVote: (i) => setSheet(() => previewVote = i),
                ),
                const SizedBox(height: 6),
                Text(
                    tr('Preview — not posted. Posting needs sign-in/admin and Firebase configuration.'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12)),
              ],
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: c.onSurface, foregroundColor: c.surface),
                  onPressed: () async {
                    if (question.text.trim().isEmpty || opts.length < 2) {
                      _showSnack(SnackBar(
                          content: Text(
                              tr('Add a question and at least 2 options.'))));
                      return;
                    }
                    if (user?['admin'] == true) {
                      try {
                        await _ch.invokeMethod('chatPoll', {
                          'question': question.text.trim(),
                          'options': jsonEncode(opts),
                        });
                        if (sheet.mounted) Navigator.pop(sheet);
                        return;
                      } catch (_) {
                        // Native refused (no Firebase/admin): preview.
                      }
                    }
                    setSheet(() {
                      preview = true;
                      previewVote = null;
                    });
                  },
                  child: Text(tr('Post')),
                ),
              ),
            ]),
          );
        },
      ),
    ).whenComplete(() {
      // Exit animation rebuilds fields after the future completes.
      Future<void>.delayed(const Duration(milliseconds: 400), () {
        question.dispose();
        for (final o in options) {
          o.dispose();
        }
      });
    });
  }

  /// GIF/Sticker sheet (old gfp): GIF|Sticker tabs, Search GIPHY,
  /// Trending grid. No GIPHY key in the app: items come from the
  /// Worker (GET /community/giphy?kind=gif|sticker&q=… ->
  /// {"items":[{"preview":url,"url":url}]}, key in Worker secret).
  /// Until that route is live, the grid honestly shows GIFs/
  /// stickers already in the feed/cache and says search is off.
  void _gifSheet(String startTab) {
    var tab = startTab; // gif | sticker
    var queryText = '';
    _gifCtl.clear();
    List<({String preview, String url})>? items;
    var loading = true;
    var routeOff = false;
    Timer? debounce;
    var seq = 0;
    var started = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) {
          Future<void> load() async {
            if (!sheet.mounted) return;
            final my = ++seq;
            setSheet(() => loading = true);
            final found = <({String preview, String url})>[];
            var off = false;
            try {
              final client = HttpClient()
                ..connectionTimeout = const Duration(seconds: 10);
              try {
                final uri = Uri.parse(
                        'https://onair-ai.tausif01729.workers.dev/community/giphy')
                    .replace(queryParameters: {
                  'kind': tab,
                  if (queryText.trim().isNotEmpty) 'q': queryText.trim(),
                });
                final res = await (await client.getUrl(uri))
                    .close()
                    .timeout(const Duration(seconds: 20));
                final body = await res
                    .transform(utf8.decoder)
                    .join()
                    .timeout(const Duration(seconds: 20));
                if (res.statusCode != 200) {
                  off = true;
                } else {
                  final decoded = jsonDecode(body);
                  final list = decoded is Map ? decoded['items'] : null;
                  if (list is List) {
                    for (final e in list.take(60)) {
                      if (e is Map && e['url'] is String) {
                        final m = _media('[$tab]${e['url']}');
                        if (m != null) {
                          final pv = e['preview'] is String
                              ? _media('[$tab]${e['preview']}')?.$2
                              : null;
                          found.add((preview: pv ?? m.$2, url: m.$2));
                        }
                      }
                    }
                  }
                }
              } finally {
                client.close();
              }
            } catch (_) {
              off = true;
            }
            if (found.isEmpty) {
              // Local preview: real GIF/sticker urls already in feed.
              final seen = <String>{};
              for (final m in messages.cast<Map>()) {
                final media = _media('${m['text'] ?? ''}');
                if (media != null && media.$1 == tab && seen.add(media.$2)) {
                  found.add((preview: media.$2, url: media.$2));
                }
              }
            }
            if (!sheet.mounted || my != seq) return;
            setSheet(() {
              items = found;
              loading = false;
              routeOff = off;
            });
          }

          if (!started) {
            started = true;
            WidgetsBinding.instance.addPostFrameCallback((_) => load());
          }
          final c = Theme.of(sheet).colorScheme;
          return SizedBox(
            height: MediaQuery.sizeOf(sheet).height * .72,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                  16, 0, 16, 16 + MediaQuery.viewInsetsOf(sheet).bottom),
              child: Column(children: [
                Row(children: [
                  for (final t in ['gif', 'sticker'])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(t == 'gif' ? 'GIF' : tr('Sticker')),
                        selected: tab == t,
                        onSelected: (_) {
                          tab = t;
                          items = null;
                          load();
                        },
                      ),
                    ),
                  Expanded(
                    child: TextField(
                      controller: _gifCtl,
                      style: TextStyle(color: c.onSurface),
                      decoration: InputDecoration(
                          hintText: tr('Search GIPHY'),
                          suffixIcon: VoiceMicButton(
                              controller: _gifCtl,
                              mode: VoiceMode.search,
                              size: 34,
                              iconSize: 19,
                              onSearch: (v) {
                                queryText = v;
                                debounce?.cancel();
                                load();
                              })),
                      onChanged: (v) {
                        queryText = v;
                        debounce?.cancel();
                        debounce =
                            Timer(const Duration(milliseconds: 500), load);
                      },
                    ),
                  ),
                ]),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
                    child: Text(
                        tr(queryText.trim().isEmpty ? 'Trending' : 'Search'),
                        style: TextStyle(
                            fontSize: 12,
                            letterSpacing: 1.2,
                            color: c.onSurfaceVariant)),
                  ),
                ),
                if (routeOff)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                        tr('GIF search is not available yet (Worker route is not live). GIF/sticker preview from the feed is below.'),
                        style: const TextStyle(fontSize: 12)),
                  ),
                Expanded(
                  child: loading && items == null
                      ? const Center(child: CircularProgressIndicator())
                      : (items ?? []).isEmpty
                          ? Center(child: Text(tr('No GIFs found.')))
                          : GridView.builder(
                              addAutomaticKeepAlives: false,
                              physics: const BouncingScrollPhysics(),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                      crossAxisCount: 3,
                                      mainAxisSpacing: 6,
                                      crossAxisSpacing: 6),
                              itemCount: items!.length,
                              itemBuilder: (_, i) => InkWell(
                                borderRadius: BorderRadius.circular(14),
                                onTap: () async {
                                  if (_blocked()) return;
                                  try {
                                    await _ch.invokeMethod('chatSend',
                                        {'value': '[$tab]${items![i].url}'});
                                    if (sheet.mounted) {
                                      Navigator.pop(sheet);
                                    }
                                  } catch (_) {
                                    if (mounted) {
                                      _showSnack(SnackBar(
                                              content: Text(tr(
                                                  'Could not send, try again'))));
                                    }
                                  }
                                },
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(14),
                                  child: CachedImage(items![i].preview,
                                      fit: BoxFit.cover,
                                      cacheWidth: 360,
                                      errorBuilder: (_, __, ___) =>
                                          const Center(
                                              child: Icon(Icons
                                                  .broken_image_outlined))),
                                ),
                              ),
                            ),
                ),
              ]),
            ),
          );
        },
      ),
    ).whenComplete(() => debounce?.cancel());
  }

  Widget _content(Map m, Color color) {
    final text = m['del'] == true ? tr('Message deleted') : '${m['text'] ?? ''}';
    final pollId = _pollRe.firstMatch(text)?.group(1);
    if (pollId != null) {
      final data = polls[pollId];
      return _pollCard(pollId, data is Map ? data : null, color);
    }
    if (text.startsWith('[announce]')) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.campaign_outlined, size: 18, color: color),
          const SizedBox(width: 6),
          Text(tr('Announcement'),
              style: TextStyle(fontWeight: FontWeight.w700, color: color)),
        ]),
        const SizedBox(height: 4),
        Text(text.substring(10).trim(),
            style: TextStyle(fontSize: 16, color: color)),
      ]);
    }
    final media = _media(text);
    if (media == null) {
      return Text(text, style: TextStyle(fontSize: 16, color: color));
    }
    final (kind, url) = media;
    if (kind == 'voice') {
      // Voice note: play on tap, transcript only when asked
      // (TinyASR on this phone, cached, original kept).
      return VoiceNotePlayer(
        audioUrl: url,
        cacheId: '${m['id'] ?? url}',
        color: color,
      );
    }
    if (kind == 'vid') {
      return TextButton.icon(
          // _media only trusts direct-media hosts (Cloudinary/Giphy/
          // Tenor): play natively, never dump the tap in the browser.
          onPressed: () => play([url], const ['Video'], 0),
          icon: Icon(Icons.play_circle, color: color),
          label: Text(tr('Video'), style: TextStyle(color: color)));
    }
    // Old app: sticker sent big, min(48vw, 180px), no bubble behind it.
    final w = kind == 'sticker'
        ? math.min(180.0, MediaQuery.sizeOf(context).width * .48)
        : math.min(230.0, MediaQuery.sizeOf(context).width * .62);
    return GestureDetector(
      onTap: () => _view(url),
      onLongPress: () => _messageMenu(m),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: CachedImage(url,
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
                Text(tr('Could not load image'), style: TextStyle(color: color))),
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
    final gold = m['gold'] == true;
    final sticker = _media('${m['text'] ?? ''}')?.$1 == 'sticker';
    final bubble = GestureDetector(
      onLongPress: () => _messageMenu(m),
      child: Container(
        constraints:
            BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .78),
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: sticker
            ? const EdgeInsets.all(2)
            : const EdgeInsets.fromLTRB(16, 10, 16, 8),
        decoration: sticker
            ? const BoxDecoration()
            : BoxDecoration(
                // Own = solid white/off-white, other = dark glass.
                color: mine ? c.onSurface : c.onSurface.withValues(alpha: .13),
                border: Border.all(
                    color: c.onSurface.withValues(alpha: mine ? .0 : .18)),
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(20),
                  topRight: const Radius.circular(20),
                  bottomLeft: Radius.circular(mine ? 20 : 6),
                  bottomRight: Radius.circular(mine ? 6 : 20),
                )),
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
                          // Sticker has no bubble: own ink would vanish.
                          color: (sticker ? c.onSurface : color)
                              .withValues(alpha: .55))),
                ),
            ]),
      ),
    );
    final nameRow = Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(
        child: Text(name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontWeight: FontWeight.w700,
                // Gold name + tick, as the old app's .gld/TICK.
                color: gold ? const Color(0xFFD4A017) : c.onSurfaceVariant)),
      ),
      if (gold) ...[
        const SizedBox(width: 3),
        const Icon(Icons.verified, size: 16, color: Color(0xFFD4A017)),
      ],
    ]);
    if (mine) {
      return Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
        if (gold)
          Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 2),
              child: nameRow),
        bubble,
      ]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(left: 52, top: 8, bottom: 2),
        child: nameRow,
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
    final newDay =
        t != null && (older == null || !DateUtils.isSameDay(t, older));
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
                  DateUtils.isSameDay(t, DateTime.now())
                      ? 'Today'
                      : DateUtils.isSameDay(t,
                              DateTime.now().subtract(const Duration(days: 1)))
                          ? 'Yesterday'
                          : MaterialLocalizations.of(context)
                              .formatMediumDate(t),
                  style: TextStyle(fontSize: 12, color: c.onSurfaceVariant)),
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
    // Rebuild on language change: this tab can stay alive while
    // Settings switches en/bn/ja, and tr() reads language.value.
    return ValueListenableBuilder<String>(
      valueListenable: language,
      builder: (_, __, ___) => ScaffoldMessenger(
        key: _messenger,
        child: Scaffold(
      // Composer lives in bottomNavigationBar, not the body: a
      // floating SnackBar (e.g. the Firebase sign-in notice) then
      // sits ABOVE the composer instead of overlapping it, and the
      // bar rises with the keyboard.
      bottomNavigationBar: SafeArea(
        top: false,
        child: _composer(c),
      ),
      body: SafeArea(
        bottom: false,
        child: Column(children: [
          // Floating pill header, like the community screenshots.
          Container(
            margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: c.onSurface.withValues(alpha: .06),
              border: Border.all(color: c.onSurface.withValues(alpha: .16)),
              borderRadius: BorderRadius.circular(36),
            ),
            child: Row(children: [
              Expanded(
                child: GestureDetector(
                  onTap: user == null ? null : _profile,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(tr('Community'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w800)),
                        Text(tr('Onair community'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12, color: c.onSurfaceVariant)),
                      ]),
                ),
              ),
              _circle(query == null ? Icons.search : Icons.search_off, tr('Search'),
                  () => setState(() {
                        query = query == null ? '' : null;
                        _chatSearchCtl.clear();
                      })),
              const SizedBox(width: 6),
              _circle(Icons.people_outline, tr('Members'), _members),
              const SizedBox(width: 6),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  shape: const StadiumBorder(),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  minimumSize: const Size(0, 36),
                ),
                onPressed: () => user == null ? _signIn() : _signOut(),
                child: Text(tr(user == null ? 'Sign in' : 'Sign out')),
              ),
            ]),
          ),
          if (user == null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: Glass(
                padding: const EdgeInsets.all(14),
                child: Column(children: [
                  Text(tr('Onair Community'),
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 6),
                  Text(
                      _noticeShown ??
                          tr('Sign in with Google to chat with other Onair users.'),
                      textAlign: TextAlign.center),
                  if (fromCache) ...[
                    const SizedBox(height: 6),
                    Text(tr('Showing previously saved messages below.'),
                        style: const TextStyle(fontSize: 12)),
                  ],
                  const SizedBox(height: 10),
                  FilledButton.icon(
                      onPressed: _signIn,
                      icon: const Icon(Icons.login),
                      label: Text(tr('Continue with Google'))),
                ]),
              ),
            ),
          if (query != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: TextField(
                  controller: _chatSearchCtl,
                  autofocus: true,
                  style: TextStyle(color: c.onSurface),
                  onChanged: (v) => setState(() => query = v),
                  decoration: InputDecoration(
                      hintText: tr('Search in chat'),
                      suffixIcon: VoiceMicButton(
                          controller: _chatSearchCtl,
                          mode: VoiceMode.search,
                          size: 34,
                          iconSize: 19,
                          onSearch: (v) => setState(() => query = v)))),
            ),
          if (pins.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: Glass(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(children: [
                  const Icon(Icons.push_pin, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pins
                          .whereType<Map>()
                          .map((e) => '${e['name']}: ${e['text']}')
                          .join('  ·  '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  if (pins.length > 1)
                    Text('${pins.length}',
                        style: const TextStyle(fontSize: 12)),
                ]),
              ),
            ),
          if (_banned)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: Text(
                  tr('You cannot send messages right now. You may be blocked or timed out.'),
                  style: TextStyle(
                      fontSize: 12, color: Theme.of(context).colorScheme.error)),
            ),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 6),
                        decoration: BoxDecoration(
                          color: c.onSurface.withValues(alpha: .10),
                          border: Border.all(
                              color: c.onSurface.withValues(alpha: .16)),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(tr('Today'),
                            style: TextStyle(
                                fontSize: 12, color: c.onSurfaceVariant)),
                      ),
                      const SizedBox(height: 12),
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                            tr((query ?? '').trim().isNotEmpty
                                ? 'No messages found.'
                                : 'No messages yet. Say hello!'),
                            textAlign: TextAlign.center),
                      ),
                    ]),
                  )
                : ListView.builder(
                    addAutomaticKeepAlives: false,
                    reverse: true,
                    physics: const BouncingScrollPhysics(),
                    cacheExtent: 400,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    itemCount: shown.length,
                    itemBuilder: (_, i) => _item(shown, i, c),
                  ),
          ),
        ]),
      ),
      ),
        ),
    );
  }

  /// Pill message bar: + , Write a message, GIF, send.
  Widget _composer(ColorScheme c) => Container(
      margin: const EdgeInsets.fromLTRB(10, 4, 10, 6),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: c.onSurface.withValues(alpha: .06),
        border: Border.all(color: c.onSurface.withValues(alpha: .16)),
        borderRadius: BorderRadius.circular(36),
      ),
      child: Row(children: [
        uploading
            ? const Padding(
                padding: EdgeInsets.all(10),
                child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2)))
            : _circle(Icons.add, tr('Send image'), _attach),
        Expanded(
          child: TextField(
            controller: input,
            style: TextStyle(color: c.onSurface),
            onSubmitted: (_) => _send(),
            decoration: InputDecoration(
              hintText: tr('Write a message'),
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
            ),
          ),
        ),
        VoiceMicButton(controller: input),
        OutlinedButton(
          onPressed: () => _gifSheet('gif'),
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
          tooltip: tr('Send'),
          onPressed: _send,
          icon: const Icon(Icons.send),
        ),
      ]),
    );
}
