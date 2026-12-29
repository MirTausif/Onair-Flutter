import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint8List;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'i18n.dart' show tr;
import 'net_image.dart';

/// Dart side of the Kotlin bridge (MainActivity.kt).
const _ch = MethodChannel('onair');

/// App Check header, only for our AI/upload Worker. Empty when no token.
Future<Map<String, String>> appCheckHeaders(String url) async {
  if (Uri.tryParse(url)?.host != 'onair-ai.tausif01729.workers.dev') {
    return const <String, String>{};
  }
  try {
    final t = await _ch
        .invokeMethod<String>('appCheckToken')
        .timeout(const Duration(seconds: 8));
    if (t != null && t.isNotEmpty) return {'X-Firebase-AppCheck': t};
  } catch (_) {}
  return const <String, String>{};
}

/// Screen stays on while a player page (mini watch page) is
/// open — automatic, no Settings toggle (Ruposh 2026-12-25).
/// Refcounted: stacked mini pages must not clear the flag for
/// the page underneath when the top one closes. The native
/// fullscreen player sets the same flag on its own window.
int _keepScreenOnCount = 0;
Future<void> keepScreenOn(bool on) async {
  if (on) {
    _keepScreenOnCount++;
    if (_keepScreenOnCount > 1) return;
  } else {
    if (_keepScreenOnCount == 0) return;
    _keepScreenOnCount--;
    if (_keepScreenOnCount > 0) return;
  }
  try {
    await _ch.invokeMethod<void>('keepScreenOn', {'on': on});
  } catch (_) {
    // No native side (tests / old build): screen timeout is
    // the phone's default, never a crash.
  }
}

/// MANGAi image upload (Ruposh 2026-12-28): gallery/camera via
/// native intents (no new dependency). Native downscales to
/// max 1568px JPEG so the Worker/Gemini payload stays small.
/// Returns null on cancel/failure — caller shows an honest note.
Future<({Uint8List bytes, String name})?> pickImageBytes(
    {required bool camera}) async {
  try {
    final Map<dynamic, dynamic>? r =
        await _ch.invokeMethod<Map<dynamic, dynamic>>(
            'pickImage', {'camera': camera});
    final Object? b = r?['bytes'];
    if (b is Uint8List && b.isNotEmpty) {
      return (
        bytes: b,
        name: (r?['name'] as String?)?.trim().isNotEmpty == true
            ? r!['name'] as String
            : 'manga_image.jpg'
      );
    }
  } catch (_) {}
  return null;
}

/// Manga translate retry: page bytes -> max-2048px JPEG natively
/// (OCR payload cap; original page stays highest quality in the
/// reader). Null = native unavailable; caller may send the
/// original bytes if small enough.
Future<Uint8List?> ocrJpegBytes(Uint8List bytes) async {
  try {
    final Uint8List? r =
        await _ch.invokeMethod<Uint8List>('ocrJpeg', {'bytes': bytes});
    if (r != null && r.isNotEmpty) return r;
  } catch (_) {}
  return null;
}

/// MANGAi voice input: system speech recognizer UI (no mic
/// permission in app). Null = unavailable/cancelled.
Future<String?> speechText() async {
  try {
    return await _ch.invokeMethod<String>('speechText');
  } catch (_) {
    return null;
  }
}

/// Photo viewer auto-rotate (Ruposh 2026-12-25): native
/// FULL_SENSOR, so the photo turns with the phone even when
/// the system rotation lock is on — SystemChrome alone maps
/// to plain SENSOR and the lock kept the viewer portrait.
/// Refcounted like keepScreenOn for stacked viewers; the
/// last close restores the app's portrait lock.
int _photoRotateCount = 0;
Future<void> photoAutoRotate(bool on) async {
  if (on) {
    _photoRotateCount++;
    if (_photoRotateCount > 1) return;
  } else {
    if (_photoRotateCount == 0) return;
    _photoRotateCount--;
    if (_photoRotateCount > 0) return;
  }
  try {
    await _ch.invokeMethod<void>('photoAutoRotate', {'on': on});
  } catch (_) {
    // Old build: SystemChrome orientations still apply.
  }
}

/// Opaque slide route (Part 16 problem 85, transition ghosting).
/// The theme sets no pageTransitionsTheme, so every default
/// MaterialPageRoute ran Android's zoom transition: the incoming
/// page fades/scales in OVER the outgoing one and both show
/// blended for ~300ms — the filmed ghost overlap on detail,
/// player and Back. Part 11 fixed only Show -> mini player; this
/// is the same route for every staged push (adult detail/player
/// included). Both pages stay fully opaque, the new page simply
/// covers the old; the ColoredBox backing keeps a transparent-
/// Scaffold page (JAV hub) from showing the page underneath at
/// its edges mid-slide. Same hue as the Scaffold, alpha forced
/// to 1, settled layout unchanged.
PageRouteBuilder<T> opaqueRoute<T>(WidgetBuilder builder) =>
    PageRouteBuilder<T>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 180),
      reverseTransitionDuration: const Duration(milliseconds: 150),
      transitionsBuilder: (_, Animation<double> anim, __, Widget child) =>
          SlideTransition(
        position: Tween<Offset>(begin: const Offset(1, 0), end: Offset.zero)
            .animate(
                CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
      pageBuilder: (BuildContext context, __, ___) => ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor.withValues(alpha: 1),
        child: builder(context),
      ),
    );

/// Sound state of the inline Shorts reel (true = muted). Shared so the
/// reel's right-rail Mute/Unmute button stays in sync with the player.
/// Old app persisted this (`onairJavShortsMute`): the choice survives
/// an app restart instead of resetting to muted every launch.
class _ReelMuted extends ValueNotifier<bool> {
  _ReelMuted() : super(true);
  bool _loaded = false;
  bool _touched = false;
  @override
  set value(bool v) {
    _touched = true;
    if (v == super.value) return;
    super.value = v;
    if (_loaded) setPref('onairJavShortsMute', v ? '1' : '0');
  }

  Future<void> load() async {
    if (_loaded) return;
    final String? v = await getPref('onairJavShortsMute');
    _loaded = true;
    // A toggle made before the pref arrived wins and is persisted.
    if (_touched) {
      setPref('onairJavShortsMute', super.value ? '1' : '0');
    } else if (v != null) {
      super.value = v == '1';
    }
  }
}

final _ReelMuted reelMuted = _ReelMuted();

/// Restore the persisted reel mute choice (call on reel entry; the
/// inline player also calls it, so the rail label is right at once).
Future<void> loadReelMuted() => reelMuted.load();

final favorites = ValueNotifier<Set<String>>({});

/// Account state. Lives in bridge.dart (playlists.dart re-exports
/// authMode/profileName) because the admin gate below must read it
/// and playlists already imports bridge — the other way round was a
/// cycle, which is how admin rows leaked to guests: native Firebase
/// kept a stale verified-admin session while Dart said guest, and
/// refreshAdminVerified trusted the native answer alone.
/// authMode: '' = no choice yet (login screen), 'guest' = entered
/// as guest (native signed out), 'google' = signed in with Google
/// through the login/profile flow in this app.
class _AuthMode extends ValueNotifier<String> {
  _AuthMode() : super('');
  @override
  set value(String v) {
    super.value = v;
    // Leaving google mode (guest / sign-out / clear-all / native
    // session gone) drops admin in the same frame, whoever set it.
    if (v != 'google') adminVerified.value = false;
  }
}

final authMode = _AuthMode();
final profileName = ValueNotifier<String>('Guest');

/// Profile email is half of the admin gate: changing it to a
/// non-allowlist address (account switch, stale profile restore)
/// drops admin in the same frame, so a previously verified admin
/// session can never leave Remove/admin rows visible to the next
/// normal/guest profile (Problems 13/30/81).
class _ProfileEmail extends ValueNotifier<String> {
  _ProfileEmail() : super('');
  @override
  set value(String v) {
    super.value = v;
    if (!isAdminEmail(v)) adminVerified.value = false;
  }
}

final profileEmail = _ProfileEmail();
final profilePhoto = ValueNotifier<String>(''); // Google avatar URL

/// Admin is ONLY these two emails (Ruposh 2026-12-24). Enforced
/// here in Dart AND in Chat.kt isAdmin: signed in (authMode
/// 'google' + live native user) + email verified + exact allowlist
/// match (trim + case-insensitive). Any other signed-in user and
/// every guest is not admin, whatever a native/server 'admin' flag
/// claims on its own.
const adminEmails = <String>{
  'its.ruposhh@gmail.com',
  'tausif01729@gmail.com',
};

bool isAdminEmail(String? email) =>
    adminEmails.contains((email ?? '').trim().toLowerCase());

/// Verified-admin state (old app sitesIsAdmin): true ONLY when
/// Dart auth state is google-signed-in AND the native side confirms
/// a signed-in, email-verified admin account (Chat.kt isAdmin, same
/// two emails as the Firestore rules). The setter itself enforces
/// the Dart half, so every writer — refreshAdminVerified, the
/// chatUser push handled in community.dart, any future caller —
/// is gated the same way: a stale native admin session can never
/// turn admin rows on for a guest / signed-out profile.
class _AdminVerified extends ValueNotifier<bool> {
  _AdminVerified() : super(false);
  // Live re-check on every read: even a stored true left by an
  // older writer reads false the moment auth mode or the profile
  // email stops matching the exact allowlist.
  @override
  bool get value =>
      super.value &&
      authMode.value == 'google' &&
      isAdminEmail(profileEmail.value);
  @override
  set value(bool v) {
    // The setter is the last line for every writer: google mode
    // AND the current profile email on the exact allowlist.
    // Writers that learn a fresher email (applyChatUserState,
    // signInWithGoogle) sync profileEmail before setting this.
    super.value =
        v && authMode.value == 'google' && isAdminEmail(profileEmail.value);
  }
}

final adminVerified = _AdminVerified();

/// Native user state (Chat.kt userState):
/// {configured, user, admin, email, name, uid}. Null when the
/// native side cannot answer (old build / channel failure) —
/// callers then keep admin off and do not downgrade the profile.
Future<Map?> chatUserState() async {
  try {
    return await _ch
        .invokeMethod<Map>('chatUserState')
        .timeout(const Duration(seconds: 5));
  } catch (_) {
    return null;
  }
}

/// Applies one native user-state map to the Dart account state.
/// A native user while Dart is guest/'' is a stale or Community-only
/// session: it never promotes the profile and never enables admin
/// (the setter gate). A google profile whose native session is gone
/// (signed out in Community, revoked, cleared) is downgraded to the
/// login screen honestly instead of showing a signed-in profile
/// with no session behind it — only when Firebase is configured,
/// so a build without config does not kick the user out.
void applyChatUserState(Map? s) {
  if (s == null) {
    adminVerified.value = false;
    return;
  }
  final bool user = s['user'] == true;
  final String stateEmail = '${s['email'] ?? ''}'.trim();
  if (authMode.value == 'google') {
    if (!user) {
      if (s['configured'] == true) {
        profileName.value = 'Guest';
        profileEmail.value = '';
        profilePhoto.value = '';
        setPref('profileName', 'Guest');
        setPref('profileEmail', '');
        setPref('profilePhoto', '');
        setPref('authMode', '');
        authMode.value = ''; // also forces adminVerified false
      } else {
        adminVerified.value = false;
      }
      return;
    }
    final String name = '${s['name'] ?? ''}'.trim();
    if (name.isNotEmpty && name != profileName.value) {
      profileName.value = name;
      setPref('profileName', name);
    }
    if (stateEmail != profileEmail.value) {
      profileEmail.value = stateEmail;
      setPref('profileEmail', stateEmail);
    }
    final String photo = '${s['photo'] ?? ''}'.trim();
    if (photo != profilePhoto.value) {
      profilePhoto.value = photo;
      setPref('profilePhoto', photo);
    }
  }
  // All four, never the native flag alone: live user + native
  // admin verdict + email verified + exact allowlist email. The
  // setter additionally requires google mode + allowlist profile.
  adminVerified.value = user &&
      s['admin'] == true &&
      s['emailVerified'] == true &&
      isAdminEmail(stateEmail);
}

Future<void> refreshAdminVerified() async {
  final Map? s = await chatUserState();
  if (s != null) {
    applyChatUserState(s);
    return;
  }
  // Old native build without chatUserState: chatAdmin alone, still
  // through the google gate in the setter.
  try {
    adminVerified.value =
        await _ch.invokeMethod<bool>('chatAdmin') ?? false;
  } catch (_) {
    adminVerified.value = false;
  }
}

bool _signingIn = false;

/// Real Google sign-in (Chat.kt signIn -> Google picker -> Firebase
/// credential). The native call replies only when the flow finishes,
/// with a code Dart maps to localized UI — native error text is
/// never shown raw (it is Bangla; English mode must stay English).
/// Returns 'ok' | 'cancelled' | 'not_configured[:detail]' |
/// 'failed[:detail]' | 'busy'. Detail names the exact missing
/// config piece / native error code for the dialog.
/// On 'ok' the Dart account becomes google-signed-in (persisted),
/// profile name/email land, and admin follows the native verdict.
Future<String> signInWithGoogle() async {
  if (_signingIn) return 'busy';
  _signingIn = true;
  try {
    final Map? r = await _ch
        .invokeMethod<Map>('chatSignIn', {'quiet': true})
        .timeout(const Duration(minutes: 5));
    if (r == null) return 'failed';
    final String code = '${r['code'] ?? 'failed'}';
    if (code != 'ok' || r['user'] != true) {
      if (const {'cancelled', 'busy'}.contains(code)) return code;
      // Keep the native detail (missing config piece, ApiException
      // status, Firebase error code): a bare 'not available' /
      // 'failed' made every login failure undiagnosable.
      final String detail = '${r['detail'] ?? ''}'.trim();
      final String base = code == 'not_configured' ? code : 'failed';
      return detail.isEmpty ? base : '$base:$detail';
    }
    final String name = '${r['name'] ?? ''}'.trim();
    final String email = '${r['email'] ?? ''}'.trim();
    final String photo = '${r['photo'] ?? ''}'.trim();
    // authMode + email first: the admin setter gate reads both.
    authMode.value = 'google';
    profileName.value = name.isEmpty ? 'Guest' : name;
    profileEmail.value = email;
    profilePhoto.value = photo;
    await setPref('authMode', 'google');
    await setPref('profileName', profileName.value);
    await setPref('profileEmail', email);
    await setPref('profilePhoto', photo);
    adminVerified.value = r['admin'] == true &&
        r['emailVerified'] == true &&
        isAdminEmail(email);
    // Re-read once: email-verified/admin can settle a beat after the
    // credential lands; a stale false here hid admin rows until the
    // next Settings open.
    await refreshAdminVerified();
    return 'ok';
  } on TimeoutException {
    // Release the native pending result too, or every later tap
    // answers 'busy' until the process dies.
    try {
      await _ch.invokeMethod('chatSignInCancel');
    } catch (_) {}
    return 'failed:timeout';
  } catch (_) {
    return 'failed';
  } finally {
    _signingIn = false;
  }
}

/// Signs the native Firebase/Google session out and drops admin.
/// Guest choice and sign-out both go through here so no stale
/// native session survives behind a guest profile.
Future<void> nativeSignOut() async {
  adminVerified.value = false;
  profilePhoto.value = '';
  setPref('profilePhoto', '');
  try {
    await _ch.invokeMethod('chatSignOut');
  } catch (_) {}
}

/// Enter/stay in the app as guest: admin gate closes this frame,
/// profile is plainly guest, native session signed out so nothing
/// stale survives behind the guest (Community sign-out uses this;
/// playlists.chooseGuest is the login-screen twin).
Future<void> becomeGuest() async {
  authMode.value = 'guest';
  profileName.value = 'Guest';
  profileEmail.value = '';
  profilePhoto.value = '';
  adminVerified.value = false;
  await setPref('authMode', 'guest');
  await setPref('profileName', 'Guest');
  await setPref('profileEmail', '');
  await setPref('profilePhoto', '');
  await nativeSignOut();
}

/// Firestore sharedSites (guest read, admin write; old app
/// collection of the same name): [{id,name,url,ad,tag}].
/// Cached in a pref so guests/offline still see the last list.
final sharedSites = ValueNotifier<List<Map>>([]);

/// Encoded shared entries are NOT websites: Firestore also carries
/// rows like https://starx.onair/<token> (name 'starx'), one per
/// token, for search/fetch. Shown raw in My websites they became
/// endless duplicate 'starx' rows and inflated the Built-in count
/// (130 on Ruposh's phone). They stay in [sharedSites] untouched —
/// only the My websites Built-in display excludes them, via
/// [builtInSharedSites] below. Never filter them out of
/// [applySharedSites]/the cache, or their real search/fetch use
/// (and any future reader of the raw list) breaks.
bool isEncodedSharedSiteUrl(String url) {
  final String host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'starx.onair' || host.endsWith('.starx.onair');
}

/// Dedupe key for a website row: normalized host + path only, so
/// http/https, www./bare, a trailing slash or a tracking query on
/// the same site collapse to one row, while genuinely different
/// paths on one host (example.com/movies vs example.com/series)
/// stay separate websites.
String normalizedSiteKey(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return url.trim().toLowerCase();
  String host = uri.host.toLowerCase();
  if (host.startsWith('www.')) host = host.substring(4);
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  String path = uri.path.toLowerCase().replaceAll(_slashRunRe, '/');
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path.isEmpty) path = '/';
  final String port = uri.hasPort &&
          !((uri.scheme == 'http' && uri.port == 80) ||
              (uri.scheme == 'https' && uri.port == 443))
      ? ':${uri.port}'
      : '';
  return '$host$port$path';
}

/// The real Built-in websites for display: [sites] (already
/// adult-filtered by the caller, so a hidden adult duplicate can
/// never shadow a visible row) minus encoded starx.onair entries,
/// each normalized site once, first row wins. The raw
/// [sharedSites] list itself is never mutated by this.
List<Map> builtInSharedSites(List<Map> sites) {
  final Set<String> seen = <String>{};
  final List<Map> out = <Map>[];
  for (final Map e in sites) {
    final String url = '${e['url'] ?? ''}'.trim();
    if (!url.toLowerCase().startsWith('http')) continue;
    if (isEncodedSharedSiteUrl(url)) continue;
    if (!seen.add(normalizedSiteKey(url))) continue;
    out.add(e);
  }
  return out;
}

/// Firestore hides (guest read, admin write): [{k,m,e,sn}] where
/// k is a video/episode URL, m='hide' removes it, m='num' is an
/// episode renumber record. Applied in Show sourcesFor.
final hides = ValueNotifier<List<Map>>([]);

// Cached lookup set, rebuilt only when applyHides replaces the
// list: the old linear scan (with a string interpolation per row)
// ran per source row in Show/adult filtering, up to 5000 hides x
// every candidate.
List<Map>? _hideSetFor;
Set<String> _hideSet = const <String>{};

bool isHiddenUrl(String url) {
  if (url.isEmpty || hides.value.isEmpty) return false;
  if (!identical(_hideSetFor, hides.value)) {
    _hideSetFor = hides.value;
    _hideSet = <String>{
      for (final h in hides.value)
        if (h['m'] != 'num') '${h['k']}',
    };
  }
  return _hideSet.contains(url);
}

// Generation guards: a big cached JSON string now decodes in an
// isolate, so a slow cache restore must not land after (and
// overwrite) a fresher native push; same for the cache re-encode.
int _sharedGen = 0;
int _hidesGen = 0;

/// Re-encode the cache pref off the UI thread: jsonEncode of up to
/// 2000/5000 rows ran synchronously on every Firestore push.
void _cacheRows(String key, List<Map> rows, bool Function() stillCurrent) {
  compute(jsonEncode, rows).then((encoded) {
    if (stillCurrent()) setPref(key, encoded);
  }).catchError((Object _) {
    // Non-sendable row values: fall back to the old sync encode.
    // Guarded: a non-JSON row value must not become an unhandled
    // async error (the old sync encode threw into apply's catch).
    try {
      if (stillCurrent()) setPref(key, jsonEncode(rows));
    } catch (_) {}
  });
}

void applySharedSites(dynamic a) {
  final gen = ++_sharedGen;
  void applyList(dynamic list) {
    if (gen != _sharedGen || list is! List) return;
    sharedSites.value = [
      for (final e in list.take(2000))
        if (e is Map && '${e['url'] ?? ''}'.startsWith('http')) e
    ];
    _cacheRows('sharedSitesCache', sharedSites.value,
        () => gen == _sharedGen);
  }

  try {
    // Startup cache restore can be hundreds of KB: decoding it on
    // the UI thread stalled the first frames.
    if (a is String && a.length > 32768) {
      compute(jsonDecode, a).then(applyList).catchError((Object _) {});
    } else {
      applyList(a is String ? jsonDecode(a) : a);
    }
  } catch (_) {}
}

void applyHides(dynamic a) {
  final gen = ++_hidesGen;
  void applyList(dynamic list) {
    if (gen != _hidesGen || list is! List) return;
    hides.value = [
      for (final e in list.take(5000))
        if (e is Map && '${e['k'] ?? ''}'.startsWith('http')) e
    ];
    _cacheRows('hidesCache', hides.value, () => gen == _hidesGen);
  }

  try {
    if (a is String && a.length > 32768) {
      compute(jsonDecode, a).then(applyList).catchError((Object _) {});
    } else {
      applyList(a is String ? jsonDecode(a) : a);
    }
  } catch (_) {}
}

/// Native pushes sharedSites/hides on this channel. Community
/// installs its own handler while open and forwards these two;
/// this installer is the handler the rest of the time.
void installBridgeHandler() {
  _ch.setMethodCallHandler((call) async {
    if (call.method == 'sharedSitesPush') applySharedSites(call.arguments);
    if (call.method == 'hidesPush') applyHides(call.arguments);
    if (call.method == 'chatUser') {
      // Native session changed (sign-in/out, Community included).
      // Same rules as applyChatUserState: never promotes a guest,
      // a google profile with no native session downgrades, admin
      // only through the google gate. chatError is not shown here:
      // its text is Bangla and the sign-in flow reports codes that
      // Dart localizes; Community shows its own notice while open.
      final dynamic a = call.arguments;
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
    }
    return null;
  });
}

bool _sharedStarted = false;

/// Guest read: starts the sharedSites/hides listeners (Firestore
/// rules decide; no sign-in needed for read in the old rules)
/// and restores the cached lists first. Admin writes go through
/// sharedSitesAdd/Del + hidesSet/Del, gated native-side too.
Future<void> startShared() async {
  if (_sharedStarted) return;
  _sharedStarted = true;
  installBridgeHandler();
  try {
    // Parallel: two sequential pref round-trips delayed the cache
    // restore (and the listener start behind it) on cold start.
    final cached = await Future.wait<String?>([
      getPref('sharedSitesCache'),
      getPref('hidesCache'),
    ]);
    if (cached[0] != null && sharedSites.value.isEmpty) {
      applySharedSites(cached[0]);
    }
    if (cached[1] != null && hides.value.isEmpty) applyHides(cached[1]);
  } catch (_) {}
  try {
    await Future.wait([
      _ch.invokeMethod('sharedSitesStart'),
      _ch.invokeMethod('hidesStart'),
    ]);
  } catch (_) {}
}

/// Admin-only writes (native re-checks the verified admin).
Future<bool> sharedSitesAdd(List<Map> sites) async {
  if (!adminVerified.value) return false;
  try {
    return await _ch.invokeMethod<bool>(
            'sharedSitesAdd', {'value': jsonEncode(sites)}) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<bool> sharedSitesDel(String id) async {
  if (!adminVerified.value) return false;
  try {
    return await _ch.invokeMethod<bool>('sharedSitesDel', {'value': id}) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<bool> hidesSet(List<Map> rows) async {
  if (!adminVerified.value) return false;
  try {
    return await _ch.invokeMethod<bool>(
            'hidesSet', {'value': jsonEncode(rows)}) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<bool> hidesDel(List<String> urls) async {
  if (!adminVerified.value) return false;
  try {
    return await _ch.invokeMethod<bool>(
            'hidesDel', {'value': jsonEncode(urls)}) ??
        false;
  } catch (_) {
    return false;
  }
}

/// appStats: one anonymous record per install (old app shape).
/// Ping is guest-writable for its own install id; reading the
/// collection is admin-only (native + Firestore rules).
Future<void> appStatsPing() async {
  try {
    var id = await getPref('installId') ?? '';
    if (!_installIdRe.hasMatch(id)) {
      id = 'i${DateTime.now().millisecondsSinceEpoch}'
          '${Object().hashCode.abs()}';
      await setPref('installId', id);
    }
    final first = await getPref('appStatsFirst') == null;
    if (first) await setPref('appStatsFirst', '1');
    await _ch.invokeMethod('appStatsPing', {
      'value': jsonEncode({'id': id, 'sess': 1, 'first': first})
    });
  } catch (_) {}
}

Future<List<Map>> appStatsLoad() async {
  if (!adminVerified.value) return const [];
  try {
    final r = await _ch.invokeMethod<List>('appStatsLoad');
    return [for (final e in r ?? const []) if (e is Map) e];
  } catch (_) {
    return const [];
  }
}

Future<void>? _favoritesLoading;

Future<void> loadFavorites() {
  // Cache the future: a toggle before the first load landed ran on
  // an empty set, overwrote the pref with that one entry, then the
  // load resurrected the old set in memory (all favourites lost on
  // the next toggle). Same guard LocalMarks already has.
  return _favoritesLoading ??= () async {
    try {
      final s = await _ch.invokeMethod<String>('get', {'key': 'fav'});
      final dynamic decoded = s == null ? null : jsonDecode(s);
      if (decoded is List) {
        // Filter, don't cast: one non-string entry threw and emptied
        // the whole set, and the next toggle clobbered the pref.
        // Cap count/length: a corrupt pref with 100k entries was
        // held in memory and re-encoded whole on every toggle.
        favorites.value = {
          for (final e in decoded.take(5000))
            if (e is String && e.length <= 2048) e
        };
      } else if (s != null) {
        // Corrupt/non-list pref: do not cache the empty set as if it
        // were the truth -- the next toggle would overwrite the pref
        // and lose every favourite. A later call retries the load.
        _favoritesLoading = null;
      }
    } catch (e) {
      // Same: a transient channel failure must not pin an empty set
      // for the whole session (toggle would clobber the real pref).
      _favoritesLoading = null;
      if (kDebugMode) debugPrint('Favorites load failed: $e');
    }
  }();
}

Future<void> toggleFavorite(String url) async {
  if (url.isEmpty || url.length > 2048) return;
  await loadFavorites();
  final next = {...favorites.value};
  if (!next.remove(url)) next.add(url);
  favorites.value = next;
  await setPref('fav', jsonEncode(next.toList()));
}

Future<String> netType() async {
  try {
    return await _ch.invokeMethod<String>('netType') ?? 'Offline';
  } catch (_) {
    return 'Offline';
  }
}

/// Native page fetch (MainActivity httpText, old AN.tubeText):
/// WebView UA + CookieManager cookies (Verify clearance actually
/// reaches the resolver), Referer, manual redirects, gzip.
/// Returns {status, body, url, contentType} or null when the native
/// side is unavailable / transport failed — callers fall back to
/// Dart HttpClient, never to an empty page.
Future<Map<dynamic, dynamic>?> nativeHttpText(String url,
    {String referer = '',
    String method = 'GET',
    String body = '',
    Map<String, String> headers = const <String, String>{},
    int timeoutSec = 15}) async {
  if (url.length > 8192 || !_isWebUrl(url)) return null;
  try {
    final r = await _ch.invokeMethod<Map<dynamic, dynamic>>('httpText', {
      'url': url,
      'referer': _cleanReferer(referer),
      'method': method,
      'body': body,
      'headers': headers,
      'timeoutSec': timeoutSec,
    }).timeout(Duration(seconds: timeoutSec + 3));
    if (r == null || r['status'] is! num) return null;
    return r;
  } catch (_) {
    return null;
  }
}

/// Native image bytes (MainActivity httpBytes): WebView UA +
/// CookieManager cookies, like nativeHttpText but binary-safe.
/// Mitaku only: mitaku.net answers 403 to the Dart image client
/// and to the Worker /img proxy (live 2026-12-25), so its covers
/// sat on letter placeholders while the listing itself loaded
/// fine from kiutaku.com. The native fetch is the same path the
/// Verify browser's clearance reaches. Null on any failure —
/// callers fall back to the normal image chain.
Future<Uint8List?> nativeHttpBytes(String url,
    {String referer = '', int timeoutSec = 15}) async {
  if (url.length > 8192 || !_isWebUrl(url)) return null;
  try {
    final Uint8List? r = await _ch.invokeMethod<Uint8List>('httpBytes', {
      'url': url,
      'referer': _cleanReferer(referer),
      'timeoutSec': timeoutSec,
    }).timeout(Duration(seconds: timeoutSec + 3));
    return (r == null || r.isEmpty) ? null : r;
  } catch (_) {
    return null;
  }
}

/// Mitaku image via hidden WebView (real browser engine):
/// mitaku.net Cloudflare walls plain HttpURLConnection even
/// with the Verify jar + browser UA (phone FAIL 2026-12-26),
/// so the native side loads mitaku.net in an offscreen
/// WebView session and fetches the image same-origin.
/// mitaku.net hosts only (enforced native-side too).
Future<Uint8List?> nativeMitakuImage(String url,
    {int timeoutSec = 25}) async {
  if (url.length > 8192 || !_isWebUrl(url)) return null;
  try {
    final Uint8List? r =
        await _ch.invokeMethod<Uint8List>('mitakuImage', {
      'url': url,
      'timeoutSec': timeoutSec,
    }).timeout(Duration(seconds: timeoutSec + 5));
    return (r == null || r.isEmpty) ? null : r;
  } catch (_) {
    return null;
  }
}

/// Hidden browser page (old hiddenPageText): the rendered HTML of a
/// page that a plain HTTP request cannot read (Cloudflare check or a
/// JS-built list). [waitFor] = text that must be in the HTML before it
/// is returned (the list cards). [initJs] (Ai Slop only) is evaluated
/// in the page from load start and on every poll, e.g. to set the
/// Perchance embed's own safety setting in its localStorage before
/// generation finishes. [html]/[baseUrl] (Ai Slop only) load a
/// parent page we control from [baseUrl]'s origin instead of [url].
/// [queueSec] is extra Dart-side patience for jobs that may wait
/// in the native hidden-page queue (Ai Slop parallel tiles): the
/// native limit only starts when the job runs, so without it Dart
/// would give up on a generation still legitimately queued,
/// so the Perchance embed runs in an iframe with a real parent
/// answering its handshake, like on the website. null = no page.
Future<String?> nativeHiddenPage(String url,
    {String waitFor = '',
    int timeoutSec = 18,
    String initJs = '',
    String html = '',
    String baseUrl = '',
    int queueSec = 0}) async {
  if (url.length > 8192 || !_isWebUrl(url)) return null;
  if (html.length > 30000) return null;
  try {
    final String? r = await _ch.invokeMethod<String>('hiddenPage', {
      'url': url,
      'waitFor': waitFor,
      'timeoutSec': timeoutSec,
      'initJs': initJs,
      'html': html,
      'baseUrl': baseUrl,
      // Native queue allowance (recheck M5): expired queued
      // jobs are dropped instead of running after Dart gave up.
      'queueSec': queueSec,
    }).timeout(Duration(
        seconds: timeoutSec + (initJs.isEmpty ? 5 : 40) + queueSec));
    return (r == null || r.isEmpty) ? null : r;
  } catch (_) {
    return null;
  }
}

/// Loopback / link-local / cloud-metadata hosts are never a real
/// catalogue, stream or page in this app: a malicious playlist,
/// catalogue row or redirect must not make the phone probe itself
/// or the metadata endpoint (SSRF). Private LAN hosts (192.168.*,
/// 10.*, 172.16.*) stay allowed on purpose — a user's own LAN IPTV
/// server is a legit source, so this is a narrow guard, not a
/// private-IP ban. Obfuscated numeric forms (single decimal/hex
/// integer, leading-zero octets) are blocked too: resolvers may
/// read them as loopback even though the text does not say so.
bool isLoopbackOrMetadataHost(String host) {
  final String h = host.trim().toLowerCase();
  if (h == 'localhost' ||
      h.endsWith('.localhost') ||
      h == 'metadata.google.internal') {
    return true;
  }
  if (RegExp(r'^(0x[0-9a-f]+|\d+)$').hasMatch(h) ||
      h.startsWith('0x') ||
      h.contains('.0x')) {
    return true;
  }
  final RegExpMatch? v4 =
      RegExp(r'^(\d{1,4})\.(\d{1,4})\.(\d{1,4})\.(\d{1,4})$')
          .firstMatch(h);
  if (v4 != null) {
    final List<String> parts = <String>[
      v4.group(1)!,
      v4.group(2)!,
      v4.group(3)!,
      v4.group(4)!
    ];
    if (parts.any((String p) => p.length > 1 && p.startsWith('0'))) {
      return true;
    }
    final int a = int.parse(parts[0]);
    final int b = int.parse(parts[1]);
    return a == 127 || a == 0 || (a == 169 && b == 254);
  }
  return h.contains(':') &&
      (h == '::1' ||
          h == '::' ||
          h.startsWith('fe8') ||
          h.startsWith('fe9') ||
          h.startsWith('fea') ||
          h.startsWith('feb'));
}

bool _isWebUrl(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty &&
      !isLoopbackOrMetadataHost(uri.host);
}

/// ------------------------------------------------------------------
/// Central ad / preview stream filter (all websites, Lane B).
///
/// Old build-91 filtered junk per extractor (javStreamIn:
/// thumb|preview|trailer|teaser|paywall|vip-only|poster|banner|promo|
/// sample|/ads/|adserver|doubleclick|googlesyndication|exoclick|popads;
/// MLBD page scan + player gate: img.movielinkapp.com/vid/
/// mlbd-1dm-guide.mp4; play gate: imdb videoembed / listads /
/// pre-play). The Flutter port kept those lists inside Show/adult
/// extractors only, so ad videos still reached the queue through
/// catalogue spec rows, redirect finals, download-host resolves,
/// KVS/Javtiful resolves, embed iframes and saved queues — maximum
/// websites, especially JAV sites, plus the MovieLinkBD 1DM guide
/// playing instead of the movie. This is the one shared helper every
/// resolver / probe / queue path now calls.
///
/// Two tiers:
///  - [isHardAdStreamUrl]: an ad-network host or an ad-shaped path.
///    Never legit content on any surface (Shorts/reels included).
///  - [isAdStreamUrl]: hard ad PLUS preview-class media (preview /
///    trailer / teaser / sample / freepv / promo / banner / thumb /
///    poster / paywall / guide). Blocked wherever a FULL video is
///    expected (Show, JAV/western detail, JAVair, probe green).
///    Callers whose item IS a short clip pass allowPreview: true
///    (Shorts/reel queues, bridge shorts queue) so legit shorts and
///    the western "Show trailers (0-3 min)" items are not killed by
///    their own name; YouTube/googlevideo (Drama Rush, YouTube) is
///    exempt outright, and local file/content URLs never match.
/// Preview words match as a whole path segment or as a filename
/// token at the end / beside a quality-number token, never as a
/// substring of a title slug ("Trailer.Park.Boys.2024.1080p.mkv"
/// and "The.Sample.2020.mkv" stay; "movie-trailer.mp4",
/// "preview_480m.mp4", "/sample/…", "xxx_pv.mp4" go).
/// ------------------------------------------------------------------

// Hoisted patterns: these helpers run per candidate stream / queue
// item (hundreds per search or play), and each call used to build
// fresh RegExps -- including the ~50-host landing pattern below.
final RegExp _imgExtRe = RegExp(r'\.(jpg|jpeg|png|webp|gif|svg|ico)$');
final RegExp _mediaExtRe =
    RegExp(r'\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts|txt)$');
final RegExp _tokenSplitRe = RegExp(r'[^a-z0-9]+');
final RegExp _trailingDigitsRe = RegExp(r'\d+$');
final RegExp _qualityTokRe =
    RegExp(r'^(2160|1440|1080|720|540|480|360|240)[pm]?$');
final RegExp _shortNumRe = RegExp(r'^\d{1,3}$');
final RegExp _adLabelRe = RegExp(
    r'\b(trailer|teaser|preview|sample\s*video|promo\s*video|'
    r'ad\s*video|download\s*guide|1dm)\b',
    caseSensitive: false);
final RegExp _slashRunRe = RegExp(r'/+');
final RegExp _installIdRe = RegExp(r'^[A-Za-z0-9]{12,40}$');
final RegExp _refererBadRe = RegExp(r'[\s\x00-\x1f\x7f]');
final RegExp _headerNameRe = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
final RegExp _headerValueBadRe = RegExp(r'[\r\n\x00-\x1f\x7f]');

final RegExp _adHostRe = RegExp(
    r'(^|[.-])(exoclick|exosrv|juicyads|trafficjunky|trafficstars|'
    r'trafficfactory|trafficgate|ero-advertising|plugrush|adsterra|'
    r'clickadu|propellerads|hilltopads|popads|popcash|popunder|'
    r'adcash|adnium|twinred|doubleclick|googlesyndication|'
    r'googleadservices|adnxs|adsrvr|taboola|outbrain|mgid|'
    r'revcontent|criteo|adform|smartadserver|rubiconproject|openx|'
    r'pubmatic|amazon-adsystem|adblade|admaven|ad-maven|galaksion|'
    r'clickaine|evadav|mondiad|richpush|datspush|a-ads|coinzilla|'
    r'adnow|adpushup|adserver|adsystem|adnetwork|adtech|yieldmo|'
    r'sharethrough|triplelift|indexexchange|casalemedia|lijit|'
    r'sonobi|gumgum|33across|kargo|conversant|bidswitch|appnexus|'
    r'contextweb|pulsepoint|sovrn|valueimpression|adthrive|'
    r'mediavine|setupad|nitropay|snigel|venatus|primis|connatix|'
    r'smartpop|hilltop|juicy|exo-click)([.-]|$)');

const Set<String> _hardAdSegments = <String>{
  'ad', 'ads', 'advert', 'adverts', 'advertisement', 'advertisements',
  'preroll', 'pre-roll', 'pre_roll', 'vast', 'vmap', 'adserver',
  'adstream', 'adbreak', 'ad-break', 'commercial', 'commercials',
  'listads', 'pre-play',
};

const Set<String> _previewSegments = <String>{
  'preview', 'previews', 'trailer', 'trailers', 'teaser', 'teasers',
  'sample', 'samples', 'promo', 'promos', 'pv', 'freepv', 'thumb',
  'thumbs', 'thumbnail', 'thumbnails', 'poster', 'posters', 'banner',
  'banners', 'paywall', 'vip-only', 'vip_only',
};

const Set<String> _previewTokens = <String>{
  'preview', 'trailer', 'teaser', 'sample', 'freepv', 'promo',
  'banner', 'thumb', 'thumbnail', 'poster', 'paywall', 'advert',
  'preroll',
};

bool _isQualityToken(String t) =>
    _qualityTokRe.hasMatch(t) ||
    _shortNumRe.hasMatch(t) ||
    t == 'official' ||
    t == 'hd' ||
    t == 'full' ||
    t == 'm' ||
    t == 'w';

/// Hard ad only: ad-network host, ad-shaped path/query, the MLBD
/// 1DM guide, IMDb ad placeholders, test/sample-video files.
bool isHardAdStreamUrl(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  final String host = uri.host.toLowerCase();
  final String path = uri.path.toLowerCase();
  if (_imgExtRe.hasMatch(path)) {
    return false; // an image is not an ad video
  }
  // MovieLinkBD 1DM download-guide ad (posters live at /poster_…,
  // only the guide/promo videos live under movielinkapp /vid/).
  if ((host == 'img.movielinkapp.com' || host.endsWith('.movielinkapp.com')) &&
      path.startsWith('/vid/')) {
    return true;
  }
  if (path.contains('1dm-guide') ||
      path.contains('1dm_guide') ||
      path.contains('mlbd-1dm') ||
      path.contains('download-guide') ||
      path.contains('download_guide')) {
    return true;
  }
  if (_adHostRe.hasMatch(host) || host == 'media.net' ||
      host.endsWith('.media.net')) {
    return true;
  }
  for (final String label in host.split('.')) {
    if (label == 'ad' ||
        label == 'ads' ||
        label.startsWith('ads-') ||
        label.startsWith('ad-') ||
        label.endsWith('-ads')) {
      return true;
    }
  }
  final List<String> segs =
      path.split('/').where((String s) => s.isNotEmpty).toList();
  for (final String seg in segs) {
    if (_hardAdSegments.contains(seg)) return true;
  }
  if (path.contains('/videoembed') ||
      path.contains('/listads') ||
      path.contains('/pre-play') ||
      path.contains('bigbuckbunny') ||
      path.contains('test-videos') ||
      path.contains('sample-videos')) {
    return true;
  }
  // Filename token ad/ads/preroll/advert at the end or beside a
  // quality token ("ad.mp4", "site-ad-720p.mp4", "preroll_1.mp4").
  if (segs.isNotEmpty) {
    final String stem = segs.last.replaceAll(
        _mediaExtRe, '');
    final List<String> toks =
        stem.split(_tokenSplitRe).where((String t) => t.isNotEmpty).toList();
    for (int i = 0; i < toks.length; i++) {
      final String tok = toks[i].replaceAll(_trailingDigitsRe, '');
      if (tok != 'ad' && tok != 'ads' && tok != 'advert' &&
          tok != 'preroll') {
        continue;
      }
      if (i == toks.length - 1 ||
          toks.length <= 3 ||
          (i + 1 < toks.length && _isQualityToken(toks[i + 1])) ||
          (i > 0 && _isQualityToken(toks[i - 1]))) {
        return true;
      }
    }
  }
  for (final MapEntry<String, String> q in uri.queryParameters.entries) {
    final String k = q.key.toLowerCase();
    final String v = q.value.toLowerCase();
    if (k == 'ad' || k == 'ads' || k == 'preroll' || k == 'vast' ||
        v == 'preroll' || v == 'advert' || v == 'ad') {
      return true;
    }
  }
  return false;
}

/// Full filter for full-video surfaces. [allowPreview] keeps
/// preview-class media (legit shorts / kept trailers) and blocks
/// only hard ads. [label] is the server/button text when known: a
/// row labelled Trailer/Preview/Sample/Promo/Guide is that media
/// even when its URL is an opaque CDN hash.
bool isAdStreamUrl(String url,
    {bool allowPreview = false, String label = ''}) {
  if (isHardAdStreamUrl(url)) return true;
  if (allowPreview) return false;
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  final String host = uri.host.toLowerCase();
  final String path = uri.path.toLowerCase();
  if (_imgExtRe.hasMatch(path)) {
    return false; // an image is not a preview video
  }
  // YouTube / Drama Rush streams are the chosen video itself.
  if (host.contains('googlevideo.') ||
      host.contains('youtube.') ||
      host.contains('ytimg.') ||
      path.contains('/videoplayback')) {
    return false;
  }
  if (label.isNotEmpty && _adLabelRe.hasMatch(label)) {
    return true;
  }
  // DMM freepv samples + FullPorn cast preview CDN (old adult rule).
  if (path.contains('freepv') ||
      host.startsWith('cast.fullporn') ||
      path.contains('_sm_w') ||
      path.contains('_dmb') ||
      (host.contains('dmm.') &&
          (path.contains('sample') || path.contains('/pv/')))) {
    return true;
  }
  final List<String> segs =
      path.split('/').where((String s) => s.isNotEmpty).toList();
  for (final String seg in segs) {
    if (_previewSegments.contains(seg)) return true;
  }
  if (segs.isNotEmpty) {
    final String stem = segs.last.replaceAll(
        _mediaExtRe, '');
    if (stem.endsWith('_pv') ||
        stem.endsWith('-pv') ||
        stem.startsWith('pv_') ||
        stem.startsWith('pv-') ||
        stem.contains('audio-only') ||
        stem.contains('audio_only') ||
        stem.contains('vip-only') ||
        stem.contains('vip_only')) {
      return true;
    }
    final List<String> toks =
        stem.split(_tokenSplitRe).where((String t) => t.isNotEmpty).toList();
    for (int i = 0; i < toks.length; i++) {
      final String tok = toks[i].replaceAll(_trailingDigitsRe, '');
      if (!_previewTokens.contains(tok) && tok != 'guide') continue;
      // "guide" alone is a title word; only a guide beside a
      // download/1dm/how token or as the whole filename is the
      // MLBD-style guide ad.
      if (tok == 'guide' &&
          toks.length > 1 &&
          !toks.contains('download') &&
          !toks.contains('1dm') &&
          !toks.contains('how')) {
        continue;
      }
      if (i == toks.length - 1 ||
          toks.length <= 3 ||
          (i + 1 < toks.length && _isQualityToken(toks[i + 1])) ||
          (i > 0 && _isQualityToken(toks[i - 1]))) {
        return true;
      }
    }
  }
  for (final MapEntry<String, String> q in uri.queryParameters.entries) {
    final String k = q.key.toLowerCase();
    final String v = q.value.toLowerCase();
    if (k == 'preview' || k == 'trailer' || k == 'sample' ||
        v == 'preview' || v == 'trailer' || v == 'sample' ||
        v == 'teaser' || v == 'promo') {
      return true;
    }
  }
  return false;
}


/// Landing/embed HTML (Vidara/LuluVid/FileMoon /e/… and the other
/// known embed hosts, /e|embed|player/ pages, .html/.php pages) is
/// never media: ExoPlayer answers it with
/// ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED. Callers resolve embeds
/// to the actual file first (show_fetch resolveLandingOptions);
/// this gate drops any that slip through so the queue auto-nexts to
/// a real stream. A direct media extension in the path always wins,
/// and extension-less live/HLS URLs on unknown hosts stay (only
/// known embed shapes are dropped). Keep in sync with show_fetch
/// isLandingEmbedUrl and the PlayerActivity.kt gate.
final RegExp _landingHostRe = RegExp(
          r'(^|\.)(vidara\.[a-z]+|luluvid\.[a-z]+|firestream\.[a-z]+|lulustream\.[a-z]+|'
          r'filemoon\.[a-z]+|morencius\.com|vidhide[a-z]*\.[a-z]+|'
          r'streamwish\.[a-z]+|cloudwish\.[a-z]+|turbovidhls\.com|'
          r'turbocloud\.[a-z]+|vidmoly\.[a-z]+|abyss\.[a-z]+|strmup\.cc|'
          r'listeamed\.net|mixdrop\.[a-z]+|m1xdrop\.bz|dood[a-z]*\.[a-z]+|'
          r'dooood\.[a-z]+|myvidplay\.com|streamtape\.[a-z]+|voe\.[a-z]+|'
          r'earnvid\.[a-z]+|surrit\.[a-z]+|fc2stream\.tv|mostplayer\.com|'
          r'vidcloudz\.[a-z]+|mycloudz\.cc|savedvids\.com|vide0\.net|'
          r'streamhihi\.com|maxstream\.org|zumivids\.com|javhdz\.today|'
          r'supremejav\.com|evsishere\.xyz|playmogo\.com|ds2play\.[a-z]+|'
          r'f4s[a-z0-9-]*\.[a-z]+|f4jav\.xyz|sexjavhd\.online|'
          r'videplay\.us|streambeast\.upn\.one|javplayers\.com|'
          r'dooplayer\.com|vsembed\.[a-z]+|findjav\.com|javside\.[a-z]+|'
          r'emturbovid\.[a-z]+|emturbovip\.com|playmate\.to|mxdrop\.[a-z]+|'
          r'mixdroop\.[a-z]+|asianembed\.[a-z]+|streamsb\.[a-z]+|'
          r'sbplay\.[a-z]+|goload\.[a-z]+|fembed\.[a-z]+|'
          r'streamlare\.com|upstream\.to|vidoza\.net|waaw\.to|'
          r'megaplay\.buzz|rabbitstream\.net|dokicloud\.one|'
          r'vidcloud\.[a-z]+|javclan\.com|javship\.tv)$');
final RegExp _landingMediaRe =
    RegExp(r'\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts)$');
final RegExp _streamtapeRe = RegExp(r'(^|\.)streamtape\.[a-z]+$');
final RegExp _embedPathRe =
    RegExp(r'/(e|embed|player|watch)/[a-z0-9._~%/-]+$');
final RegExp _pageExtRe = RegExp(r'\.(html?|php|aspx|jsp)$');

bool _isLandingEmbedUrl(String url) {
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || !_isWebUrl(url)) return false;
  final String path = uri.path.toLowerCase();
  final String host = uri.host.toLowerCase();
  if (_landingMediaRe.hasMatch(path) ||
      // HDPlay4u /range/<token>[.js|.html] + MLBD
      // mlbd-hls*.workers.dev/(m|hly)/<token>: HLS
      // playlists, not landing (same shapes as
      // show_fetch isSlowHlsShape).
      RegExp(r'^/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$')
          .hasMatch(path) ||
      (RegExp(r'^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$')
              .hasMatch(host) &&
          RegExp(r'^/(m|hly)/[a-z0-9_-]{40,}$').hasMatch(path)) ||
      // JAV GIGA proven stream is an HLS playlist named
      // master.txt on javplayers.com/cdn/hls/… and JavMost's
      // only server answers an extensionless CDN MP4 on
      // (cdn.)mostplayer/dooplayer.com/stream?t=… (ftyp-proven
      // before seating, adult_fetch). Mini/show_fetch already
      // exempt both shapes; without the same narrow rule here
      // fullscreen dropped the seated GIGA/JavMost row from
      // the queue (Claude recheck 2026-12-26). Embed pages
      // (/video/<id>, /e/<id>) stay landing.
      (path.endsWith('.txt') &&
          RegExp(r'hls|playlist|index|stream').hasMatch(path)) ||
      ((host == 'mostplayer.com' ||
              host.endsWith('.mostplayer.com') ||
              host == 'dooplayer.com' ||
              host.endsWith('.dooplayer.com')) &&
          path.contains('/stream')) ||
      path.contains('/videoplayback') ||
      (path.endsWith('/get_video') &&
_streamtapeRe.hasMatch(uri.host.toLowerCase()))) {
    return false;
  }
  if (_landingHostRe.hasMatch(uri.host.toLowerCase())) {
    return true;
  }
  return _embedPathRe.hasMatch(path) ||
      path.contains('/embed-') ||
      _pageExtRe.hasMatch(path);
}

/// A referer is only ever a real web page URL: no CRLF/header
/// injection, no `httpfoo` prefix tricks, no bare host-less text.
String _cleanReferer(String? referer) {
  final String value = (referer ?? '').trim();
  if (value.isEmpty ||
      value.length > 4096 ||
      value.contains(_refererBadRe)) {
    return '';
  }
  return _isWebUrl(value) ? value : '';
}

/// Headers the player must never be handed: hop-by-hop/framing
/// headers are owned by the HTTP stack, and Range is owned by
/// ExoPlayer's seek logic. Cookie/Authorization pass through here
/// but are host-scoped natively (PlayerActivity) so they cannot
/// leak to a different source on auto-next.
const Set<String> _blockedHeaders = <String>{
  'host',
  'content-length',
  'connection',
  'transfer-encoding',
  'range',
  'te',
  'trailer',
  'upgrade',
  'proxy-connection',
};

Map<String, String> _cleanHeaders(Map<String, String>? headers) {
  final Map<String, String> out = <String, String>{};
  if (headers == null) return out;
  for (final MapEntry<String, String> e in headers.entries) {
    final String name = e.key.trim();
    // RFC token only; a name with ':'/CRLF could smuggle a header.
    if (!_headerNameRe.hasMatch(name)) continue;
    if (_blockedHeaders.contains(name.toLowerCase())) continue;
    final String value =
        e.value.replaceAll(_headerValueBadRe, ' ').trim();
    if (value.isEmpty || value.length > 4096) continue;
    if (name.toLowerCase() == 'referer' && _cleanReferer(value).isEmpty) {
      continue;
    }
    out[name] = value;
    if (out.length >= 16) break;
  }
  return out;
}

// Player/Browser activities are standard launchMode: a double-tap
// stacked two of them, and Back from the top one revealed the second
// still playing. Drop an identical launch repeated within 1.2 s;
// a deliberate re-open after returning takes longer than that.
String _lastLaunch = '';
int _lastLaunchMs = 0;
bool _duplicateLaunch(String sig) {
  final int now = DateTime.now().millisecondsSinceEpoch;
  if (sig == _lastLaunch && now - _lastLaunchMs < 1200) return true;
  _lastLaunch = sig;
  _lastLaunchMs = now;
  return false;
}

/// Opens the browser on its own start page.
Future<void> openBrowser() async {
  if (_duplicateLaunch('browser-home')) return;
  try {
    await _ch.invokeMethod('browse', <String, dynamic>{});
  } catch (e) {
    if (kDebugMode) debugPrint('browse failed: $e');
  }
}

/// Opens the in-app browser. [hideBar] = fullscreen, no URL bar (Kick/embeds).
/// [undercover] = BrowsOn private tab: no history, wiped on close.
/// [returnToCaller] = a Verify detour (problem 58): the user opened
/// this page only to clear a site's human check, so Close / Back at
/// the WebView root must land back on the exact Onair page that sent
/// them (Adult/JAV hub, list, detail — state untouched underneath),
/// never on the browser's own home/start page. BrowserActivity is
/// standard launchMode, so tabs stack: finishing only the top one
/// revealed an older browser tab (home) instead of Adult. Native
/// contract: MainActivity forwards the extra, and BrowserActivity's
/// close/back-at-root then returns to MainActivity with
/// FLAG_ACTIVITY_CLEAR_TOP | FLAG_ACTIVITY_SINGLE_TOP (popping every
/// stacked browser tab) before finish(). Without the flag the
/// browser keeps its normal tab behaviour (home, + tab, history).
Future<void> browse(String url,
    {bool hideBar = false,
    bool undercover = false,
    bool returnToCaller = false,
    bool autoPlay = false,
    bool verifyAutoClose = false,
    String title = ''}) async {
  // Never hand javascript:/file:/intent: URLs to the WebView.
  if (url.length > 8192 || !_isWebUrl(url)) return;
  if (_duplicateLaunch(
      'browse|$url|$hideBar|$undercover|$returnToCaller|$autoPlay')) {
    return;
  }
  try {
    await _ch.invokeMethod('browse', {
      'url': url,
      'hideBar': hideBar,
      'undercover': undercover,
      'returnToCaller': returnToCaller,
      // verifyAutoClose (Ruposh 2026-12-30): a Verify detour
      // only — native polls the page, and once the human
      // check is proven gone (clean page on the same host,
      // twice in a row) it flushes cookies and finishes the
      // browser itself, landing back on the caller page
      // where the return auto-recheck/reload already runs.
      // No bypass: the user still solves the check by hand.
      'verifyAutoClose': verifyAutoClose,
      // autoPlay: the page runs hidden and the browser's stream
      // detection hands the video it finds to Onair's player
      // (Sports embeds, 2026-12-29). title names that playback.
      'autoPlay': autoPlay,
      'title': title,
    });
  } catch (e) {
    if (kDebugMode) debugPrint('browse failed: $e');
  }
}

/// Back-stack layers inside a shell tab (problem 66). A tab page
/// with an open layer (Show search) registers [layerBackHandler]:
/// system Back at the shell root offers the press to it first, and
/// only when it declines does the shell walk its tab history.
/// [layerBackArmed] mirrors "a layer is open right now" so the
/// shell's PopScope can refuse the pop (exit) while one is open —
/// a nested PopScope cannot do this alone, because every PopScope
/// on the route is invoked, the shell's included.
bool Function()? layerBackHandler;
final ValueNotifier<bool> layerBackArmed = ValueNotifier<bool>(false);

/// The shell's own Back step (previous tab, else Home), for a tab
/// root page whose back arrow has no route to pop (Adult hub opened
/// as the Adult tab): the arrow used to be dead there while system
/// Back dumped the user on Home. Returns true when it moved.
bool Function()? shellBackRequest;

/// Opens [url] in the phone's external Chrome (Google Lens needs a
/// real browser, not the in-app WebView). Native side tries Chrome
/// first, then the default browser; returns false when neither can
/// open it so the caller can say so honestly instead of a fake toast.
Future<bool> openExternalChrome(String url) async {
  if (url.length > 8192 || !_isWebUrl(url)) return false;
  try {
    return await _ch.invokeMethod<bool>('openChrome', {'value': url}) ??
        false;
  } on MissingPluginException {
    // Older native build without openChrome: openLink is the same
    // external ACTION_VIEW, just without the Chrome package pin.
    try {
      await _ch.invokeMethod('openLink', {'value': url});
      return true;
    } catch (_) {
      return false;
    }
  } catch (e) {
    if (kDebugMode) debugPrint('openExternalChrome failed: $e');
    return false;
  }
}

/// Opens a Cast social profile in the phone's own app directly
/// (old openApp): Instagram/X/Facebook/TikTok/YouTube/IMDb are
/// package-pinned native-side, browser only if that app is absent.
/// Never Chrome-first and never the in-app WebView.
Future<bool> openSocialApp(String url) async {
  if (url.length > 8192 || !_isWebUrl(url)) return false;
  try {
    return await _ch.invokeMethod<bool>('openApp', {'value': url}) ??
        false;
  } on MissingPluginException {
    // Older native build without openApp: plain external ACTION_VIEW
    // still lets Android pick the social app over the browser.
    try {
      return await _ch.invokeMethod<bool>('openLink', {'value': url}) ??
          false;
    } catch (_) {
      return false;
    }
  } catch (e) {
    if (kDebugMode) debugPrint('openSocialApp failed: $e');
    return false;
  }
}

/// Opens the native player; next/previous move through this list.
/// [referer] is the page the chosen stream came from (referer-gated
/// HLS/CDN checks need it on the stream host, which is usually a
/// different host than the page). Prefer [referers] — one page URL
/// per queue item — when the queue mixes sources, so auto-next to
/// another site does not carry the previous site's page URL; the
/// single [referer] remains the fallback for same-source queues
/// (Show servers, YouTube qualities). Cookie/Authorization in
/// [headers] are host-scoped natively and stripped on source
/// switch to a different host.
/// [shorts] = vertical reel queue: portrait, fill-crop, loop the queue.
/// [startSec] = native start position inside urls[index] (JAVair
/// live-sync offset, part 46); 0 = from the beginning.
/// [metas] = one "site|audio|quality|label" string per queue item
/// (Show cross-source queue): the player's Source / Audio / Quality
/// menus group by it, like the old watch page. Empty for live /
/// YouTube / JAV queues, whose menus stay track-only.
/// [overlay] = OnairTV virtual-channel id (editv, phonk-hub,
/// jav-mism, gaan-bangla, ...): the native player draws that
/// channel's old in-player title/logo overlay animation.
/// [overlayLogo] = its logo PNG as base64 ('' = none embedded).
/// [overlayTitles]/[overlayCredits] = per-item song title /
/// credit for the overlay, aligned with [urls].
Future<bool> play(List<String> urls, List<String> names, int index,
        {Map<String, String>? headers,
        String? referer,
        List<String>? referers,
        List<String>? audioUrls,
        List<String>? metas,
        List<String>? subs,
        bool shorts = false,
        bool allowPreview = false,
        int startSec = 0,
        int startMs = 0,
        bool shared = false,
        int maxFallbacks = -1,
        String overlay = '',
        String overlayLogo = '',
        List<String>? overlayTitles,
        List<String>? overlayCredits,
        int epSeason = 0,
        int epEpisode = 0,
        int epTotal = 0,
        List<int>? epSeasons}) async {
  // Drop dead/malformed queue entries (spec links with no host,
  // javascript:/intent: junk) before they reach the player, keeping
  // names/referers aligned and the chosen index pointing at the
  // same item (or the next surviving one). Downloaded files play
  // from content://, file:// or an absolute path — those stay.
  final List<String> keptUrls = <String>[];
  final List<String> keptNames = <String>[];
  final List<String> keptReferers = <String>[];
  final List<String> keptAudioUrls = <String>[];
  final List<String> keptMetas = <String>[];
  final List<String> keptSubs = <String>[];
  final List<String> keptOvTitles = <String>[];
  final List<String> keptOvCredits = <String>[];
  int keptIndex = -1;
  final Set<String> keptSeen = <String>{};
  // Window around the chosen index: a catalogue-sized queue blew
  // the intent transaction and the duplicate-launch signature.
  final int from = index > 250
      ? (index - 250 > urls.length ? urls.length : index - 250)
      : 0;
  final int to = urls.length > from + 500 ? from + 500 : urls.length;
  for (int i = from; i < to; i++) {
    final String url = urls[i].trim();
    if (url.length > 8192) continue;
    final Uri? uri = Uri.tryParse(url);
    final bool playable = _isWebUrl(url) ||
        uri?.scheme == 'content' ||
        uri?.scheme == 'file' ||
        url.startsWith('/');
    if (!playable) continue;
    // Landing/embed HTML never reaches ExoPlayer (parse error
    // dialog): drop it, the next real stream in the queue plays.
    if (_isLandingEmbedUrl(url)) continue;
    // Ad/preview video never reaches ExoPlayer either (MLBD 1DM
    // guide, JAV site ad mp4s): drop it, auto-next plays the real
    // stream. Shorts queues keep preview-class clips (the short IS
    // the clip) but hard ads still go; downloaded/local files and
    // googlevideo are exempt inside the helper.
    if (_isWebUrl(url) && isAdStreamUrl(url, allowPreview: shorts || allowPreview)) {
      continue;
    }
    // An image URL is never a queue item (Img junk row), and
    // the exact same stream+meta twice is one queue item:
    // auto-next must not walk duplicates server after server.
    final String urlPath = (uri?.path ?? '').toLowerCase();
    if (_imgExtRe.hasMatch(urlPath)) continue;
    final String metaKey =
        metas != null && i < metas.length ? metas[i] : '';
    if (!keptSeen.add('$url|$metaKey')) {
      if (keptIndex < 0 && i >= index && keptUrls.isNotEmpty) {
        keptIndex = keptUrls.length - 1;
      }
      continue;
    }
    if (keptIndex < 0 && i >= index) keptIndex = keptUrls.length;
    keptUrls.add(url);
    keptNames.add(i < names.length
        ? (names[i].length > 300 ? names[i].substring(0, 300) : names[i])
        : '');
    keptReferers
        .add(_cleanReferer(referers != null && i < referers.length
            ? referers[i]
            : null));
    // Adaptive YouTube rows: separate audio track per item, kept
    // aligned through the same landing filter as names/referers.
    final String audio = audioUrls != null && i < audioUrls.length
        ? audioUrls[i].trim()
        : '';
    keptAudioUrls.add(audio.length <= 8192 &&
            _isWebUrl(audio) &&
            !isHardAdStreamUrl(audio)
        ? audio
        : '');
    keptMetas.add(metas != null && i < metas.length
        ? (metas[i].length > 200 ? metas[i].substring(0, 200) : metas[i])
        : '');
    keptSubs.add(subs != null && i < subs.length ? subs[i] : '');
    // Overlay title/credit stay aligned through the same filter.
    keptOvTitles.add(overlayTitles != null && i < overlayTitles.length
        ? (overlayTitles[i].length > 200
            ? overlayTitles[i].substring(0, 200)
            : overlayTitles[i])
        : '');
    keptOvCredits.add(overlayCredits != null && i < overlayCredits.length
        ? (overlayCredits[i].length > 200
            ? overlayCredits[i].substring(0, 200)
            : overlayCredits[i])
        : '');
  }
  if (keptUrls.isEmpty) return false;
  if (keptIndex < 0) keptIndex = keptUrls.length - 1;
  if (_duplicateLaunch(
      'play|${keptUrls.join('\n')}|$keptIndex|$shorts|$startSec|$startMs|$shared')) {
    return false;
  }
  final Map<String, String> cleanHeaders = _cleanHeaders(headers);
  final String cleanReferer = _cleanReferer(referer);
  try {
    final launched = await _ch.invokeMethod<bool>('play', {
      'urls': keptUrls,
      'names': keptNames,
      'index': keptIndex.clamp(0, keptUrls.length - 1),
      if (cleanHeaders.isNotEmpty) 'headers': cleanHeaders,
      if (cleanReferer.isNotEmpty) 'referer': cleanReferer,
      if (keptReferers.any((String r) => r.isNotEmpty))
        'referers': keptReferers,
      if (keptAudioUrls.any((String r) => r.isNotEmpty))
        'audioUrls': keptAudioUrls,
      if (keptMetas.any((String m) => m.isNotEmpty)) 'metas': keptMetas,
      if (keptSubs.any((String s) => s.isNotEmpty)) 'subs': keptSubs,
      if (shorts) 'shorts': true,
      if (startSec > 0) 'startSec': startSec,
      // Mini -> main player handoff: exact ms position and the
      // shared ExoPlayer flag (no reload / no rebuffer).
      if (startMs > 0) 'startMs': startMs,
      if (shared) 'shared': true,
      // -1 = native default (every queue item once). Live channel
      // queues pass a small cap so a dead channel does not
      // silently walk through neighbouring channels.
      if (maxFallbacks >= 0) 'maxFallbacks': maxFallbacks,
      if (overlay.isNotEmpty) 'overlay': overlay,
      // Logo PNG base64 is tens of KB; cap it so a bogus huge
      // string can never blow the intent transaction.
      if (overlay.isNotEmpty &&
          overlayLogo.isNotEmpty &&
          overlayLogo.length <= 262144)
        'overlayLogo': overlayLogo,
      if (overlay.isNotEmpty &&
          keptOvTitles.any((String t) => t.isNotEmpty))
        'overlayTitles': keptOvTitles,
      if (overlay.isNotEmpty &&
          keptOvCredits.any((String t) => t.isNotEmpty))
        'overlayCredits': keptOvCredits,
      // Series episode context (Ruposh 2026-12-28): main
      // player Next/Prev = next/prev EPISODE (cross-season),
      // never the next alternate source of the same episode.
      if (epEpisode > 0) 'epSeason': epSeason,
      if (epEpisode > 0) 'epEpisode': epEpisode,
      if (epEpisode > 0) 'epTotal': epTotal,
      if (epEpisode > 0 && epSeasons != null && epSeasons.isNotEmpty)
        'epSeasons': epSeasons,
    });
    return launched ?? true;
  } catch (e) {
    if (kDebugMode) debugPrint('play failed: $e');
    return false;
  }
}

final Set<String> _reelPreloaded = <String>{};

/// True while the mini player is buffering/playing a video.
/// Background resolve/probe work reads this and throttles itself
/// so it never steals bandwidth/CPU from the playing stream
/// (24 parallel probes froze playback on a 50 Mbps line).
bool miniPlaybackActive = false;

/// Warm the native reel disk cache with the next reels' HLS
/// manifest + first segments, so swiping to them plays at once
/// instead of buffering (Ruposh 2026-12-24, JAV Shorts).
/// Fire-and-forget, deduped per session, native caps the work.
void preloadReels(List<String> urls, {String referer = ''}) {
  final List<String> fresh = <String>[
    for (final String u in urls)
      if (_isWebUrl(u) && _reelPreloaded.add(u)) u,
  ];
  if (fresh.isEmpty) return;
  if (_reelPreloaded.length > 300) _reelPreloaded.clear();
  _ch.invokeMethod<void>('reelPreload', <String, dynamic>{
    'urls': fresh.take(4).toList(),
    'referer': referer,
  }).catchError((Object _) {});
}

/// Exclusive reels preload window (Ruposh 2026-12-27): while
/// one reel plays, the NEXT 5 in queue order warm the same
/// native reel disk cache the inline player reads through
/// (cacheMedia: true), first ~5 seconds each, next reel
/// first, one native worker. Each call supersedes the last:
/// pending/in-flight warms outside the new window are
/// dropped/cancelled, so fast scrolling or leaving reels
/// (empty window) never keeps downloading stale reels.
/// Per-url referers: every Exclusive post has its own post
/// page, one shared referer would 403 the warm. No session
/// dedupe here (unlike preloadReels): a cancelled warm must
/// be re-warmable when the user scrolls back; native
/// in-flight + already-cached spans dedupe the rest.
void preloadReelWindow(List<String> urls, List<String> referers) {
  _ch.invokeMethod<void>('reelPreload', <String, dynamic>{
    'window': true,
    'urls': urls.take(5).toList(),
    'referers': referers.take(5).toList(),
  }).catchError((Object _) {});
}

/// Inline reel video (86 Shorts / 92 Wetreel-Reddit): native ExoPlayer
/// platform view ('onair/inline', MainActivity.kt) inside the PageView.
/// Autoplays muted + loops; tap toggles sound; thin seek slider +
/// position/duration come from the player controller state poll.
/// Only the settled page should mount one (one ExoPlayer at a time);
/// swipe disposes it, which releases the native player. On error the
/// poster underneath stays visible with an honest chip — no silent
/// jump to the browser/native player.
class InlineReelVideo extends StatefulWidget {
  const InlineReelVideo(
      {super.key,
      required this.url,
      this.referer = '',
      this.cacheMedia = false,
      this.onDoubleTapLike,
      this.tapToMute = false,
      this.compactProgress = false,
      this.feedMode = false,
      this.actualRatio = true,
      this.posterUrl = '',
      this.videoWidth = 0,
      this.videoHeight = 0});
  final String url;
  final String referer;
  // Real short thumbnail shown OVER the native surface until the
  // first frame is actually playing: the AndroidView is opaque
  // black while buffering, so the poster underneath never showed
  // and every swipe landed on a black frame + spinner (video
  // 2026-12-24 22:36). Fades out once playing, never a fake frame.
  final String posterUrl;
  // Known video dimensions (Shorts API metadata, preloaded
  // with the feed): native presets the actual-ratio
  // transform from these before the first frame, so a
  // landscape short never stretches fullscreen then snaps
  // to fit. 0 = unknown; native then keeps the texture
  // hidden under the poster until the real size lands.
  final int videoWidth;
  final int videoHeight;
  // Old reel: double-tap = like ON (never un-like) + heart burst.
  // Null (Wetreel) = burst only, no like state touched here.
  final VoidCallback? onDoubleTapLike;
  // Wetreel neighbour keeps its old tap = mute (it has no rail
  // mute button); Shorts tap = play/pause like the old reel.
  final bool tapToMute;
  // JAV Shorts (Ruposh 2026-12-27): progress bar sat up against
  // the title row and could not be seeked. Compact = bar pinned
  // to the very bottom of the frame in a short row, clear of the
  // title/profile overlay, with a bigger thumb to grab. Default
  // false keeps the Wetreel neighbour exactly as before.
  final bool compactProgress;
  // Exclusive feed (Ruposh 2026-12-27): inline autoplay in the
  // scrolling feed must ALWAYS start muted + loop, whatever the
  // Shorts rail mute pref says, and its mute state is local to
  // the card (tap = mute/unmute, double-tap = pause/play) so it
  // never rewrites the persisted Shorts mute choice. Default
  // false keeps Shorts/Wetreel/Exclusive-reels exactly as before.
  final bool feedMode;
  // Actual ratio (Ruposh 2026-12-27): reels play at the video's
  // own aspect ratio, black bars top/bottom (or sides) are fine —
  // never centre-cropped to fill the screen. Native "fit" mode
  // letterboxes; the poster overlay matches (contain on black)
  // so buffering -> playing does not jump crop. Only the
  // Exclusive feed card opts out: its fixed 4:5 media box keeps
  // the Instagram feed fill, poster and video alike.
  final bool actualRatio;
  // JAV Shorts: play through the native reel disk cache that
  // preloadReels() warms for the next reels (no swipe buffering).
  final bool cacheMedia;
  // Reel viewing keeps the display on (Ruposh 2026-12-27):
  // FLAG_KEEP_SCREEN_ON via the refcounted keepScreenOn()
  // above, held only while this player is mounted, its route
  // is current and the app is resumed; released on dispose,
  // cover, background, pause and playback failure. Feed-mode
  // cards acquire only once actually playing, so a mounted
  // but paused feed card never pins the screen awake.
  @override
  State<InlineReelVideo> createState() => _InlineReelVideoState();
}

class _InlineReelVideoState extends State<InlineReelVideo>
    with WidgetsBindingObserver {
  MethodChannel? _viewCh;
  Timer? _poll;
  bool _playing = false;
  bool _failed = false;
  bool _dragging = false;
  bool _pausedAway = false; // route covered by another page
  // App backgrounded (Ruposh 2026-12-27 audio leak): kept
  // SEPARATE from _pausedAway. They used to share one flag,
  // so the 500ms tick saw the route still current (it never
  // stopped being current in background) and auto-resumed
  // the lifecycle pause — reel audio kept playing after
  // leaving the app. Tick must never resume a background
  // pause; only the resumed lifecycle event may.
  bool _backgrounded = false;
  bool _leaving = false; // own route popping: poster, no platform-view ghost
  Animation<double>? _routeAnim;
  bool _userPaused = false; // single-tap pause (old reel gesture)
  bool _screenHeld = false; // keep-screen-on ref held here

  void _setScreen(bool on) {
    if (_screenHeld == on) return;
    _screenHeld = on;
    keepScreenOn(on);
  }
  bool _feedMuted = true; // feedMode local mute (starts muted)
  IconData? _flashIcon; // centre play/pause flash, 450ms (old reel)
  Timer? _flashTimer;
  bool _burst = false; // double-tap heart burst, 650ms (old reel)
  Timer? _burstTimer;
  bool _fast = false; // long-press 2x held (old reel)
  int _posMs = 0;
  int _durMs = 0;
  // Native-reported video size: poster cover stays up until
  // metadata is known AND playing, so the reveal can never
  // show the pre-crop stretched frame.
  int _videoW = 0;
  int _videoH = 0;
  int _playingTicks = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _poll = Timer.periodic(const Duration(milliseconds: 500), (_) => _tick());
    if (!widget.feedMode) _setScreen(true);
    reelMuted.addListener(_onMuteChanged);
    loadReelMuted();
  }

  bool get _muted => widget.feedMode ? _feedMuted : reelMuted.value;

  void _onMuteChanged() {
    if (widget.feedMode) return; // local mute only, see feedMode
    _send('setMuted', {'muted': reelMuted.value});
  }

  // Feed tap = mute/unmute (Instagram feed gesture); the flash
  // icon + corner badge show the new state.
  void _toggleFeedMute() {
    setState(() => _feedMuted = !_feedMuted);
    _send('setMuted', {'muted': _feedMuted});
    _flash(_feedMuted ? Icons.volume_off : Icons.volume_up);
  }

  Future<void> _send(String method, [Map<String, dynamic>? args]) async {
    try {
      await _viewCh?.invokeMethod<void>(method, args);
    } catch (_) {
      // View disposed mid-call (swipe): nothing to command any more.
    }
  }

  // Back ghosting (85): a platform view does not follow the route
  // pop animation, so the reel rectangle hung over the page
  // underneath while the Shorts page slid away (mini player got
  // this guard in Part 10; the reel never did). Poster/black takes
  // its place for the leaving frames only. Covering pushes keep
  // the view mounted on purpose: unmounting would release the
  // native player and restart the reel on return from a profile.
  void _onRouteAnim() {
    final bool rev = _routeAnim?.status == AnimationStatus.reverse;
    if (rev != _leaving && mounted) setState(() => _leaving = rev);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final Animation<double>? a = ModalRoute.of(context)?.animation;
    if (a != _routeAnim) {
      _routeAnim?.removeListener(_onRouteAnim);
      _routeAnim = a;
      a?.addListener(_onRouteAnim);
    }
  }

  @override
  void didUpdateWidget(InlineReelVideo old) {
    super.didUpdateWidget(old);
    // Same slot, new reel: AndroidView creationParams do not
    // re-run, so without the ValueKey below + this reset the old
    // video (or its failed chip) stayed on the new page.
    if (old.url != widget.url) {
      _viewCh = null;
      _failed = false;
      _playing = false;
      _posMs = 0;
      _durMs = 0;
      _videoW = 0;
      _videoH = 0;
      _playingTicks = 0;
      // _pausedAway/_backgrounded survive a url change: the
      // new native player autoplays, and onPlatformViewCreated
      // pauses it at once if we are covered/backgrounded.
      _userPaused = false;
      _feedMuted = true; // new feed card starts muted again
      _flashIcon = null;
      _burst = false;
      _fast = false; // new native player starts at 1x
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _backgrounded = false;
      // Resume only if this route is actually on top and the
      // user had not paused: a covered reel (profile pushed
      // over it) must stay paused until _tick sees it current
      // again, or its audio plays under the covering page.
      final bool current = ModalRoute.of(context)?.isCurrent ?? true;
      if (current && !_pausedAway && !_userPaused && !_failed) {
        if (!widget.feedMode) _setScreen(true);
        _send('play');
      }
    } else {
      // inactive/hidden/paused/detached: audio stops NOW,
      // every time (not only the first transition), and the
      // screen pin drops with it.
      _backgrounded = true;
      _setScreen(false); // background: normal timeout returns
      _send('pause');
    }
  }

  bool _ticking = false;

  Future<void> _tick() async {
    // A slow native reply must not stack overlapping polls whose
    // setState calls land out of order (position jumping backwards).
    if (_ticking) return;
    _ticking = true;
    try {
      await _tickInner();
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tickInner() async {
    if (!mounted) return;
    final MethodChannel? ch = _viewCh;
    if (ch == null || _failed) return;
    // Covered by another route (e.g. actress profile): pause, resume
    // on return. Poll-driven, no RouteObserver wiring needed.
    final bool current = ModalRoute.of(context)?.isCurrent ?? true;
    if (!current && !_pausedAway) {
      _pausedAway = true;
      _setScreen(false); // covered route: screen may sleep
      await _send('pause');
      return;
    }
    if (current && _pausedAway && !_backgrounded) {
      _pausedAway = false;
      if (!widget.feedMode) _setScreen(true);
      if (!_userPaused && !_failed) await _send('play');
    }
    if (_backgrounded) {
      // Belt: if a tick still runs while backgrounded and
      // anything restarted playback, pause it again.
      await _send('pause');
      return;
    }
    if (!mounted) return;
    try {
      final Map<dynamic, dynamic>? st =
          await ch.invokeMethod<Map<dynamic, dynamic>>('state');
      if (!mounted || st == null) return;
      final String err = '${st['error'] ?? ''}';
      setState(() {
        // Wrong-typed/negative native values must not throw here
        // or break the Slider (value outside 0..max asserts).
        final Object? pos = st['positionMs'];
        final Object? dur = st['durationMs'];
        if (!_dragging) {
          _posMs = pos is num ? pos.toInt().clamp(0, 86400000) : 0;
        }
        _durMs = dur is num ? dur.toInt().clamp(0, 86400000) : 0;
        final Object? vw = st['videoWidth'];
        final Object? vh = st['videoHeight'];
        _videoW = vw is num ? vw.toInt().clamp(0, 16384) : 0;
        _videoH = vh is num ? vh.toInt().clamp(0, 16384) : 0;
        if (_posMs > _durMs && _durMs > 0) _posMs = _durMs;
        _playing = st['playing'] == true;
        _playingTicks = _playing ? _playingTicks + 1 : 0;
        if (_playing && !_userPaused && !_backgrounded) {
          _setScreen(true);
        } else if (_userPaused) {
          _setScreen(false); // paused: screen may sleep
        }
        if (err.isNotEmpty) {
          _failed = true;
          _setScreen(false); // not playing: no screen pin
        }
      });
    } catch (_) {
      // View disposed mid-poll (swipe): next tick has no channel use.
    }
  }

  void _flash(IconData icon) {
    _flashTimer?.cancel();
    setState(() => _flashIcon = icon);
    _flashTimer = Timer(const Duration(milliseconds: 450), () {
      if (mounted) setState(() => _flashIcon = null);
    });
  }

  // Old reel single tap = play/pause (mute is the rail button only).
  void _togglePlay() {
    if (_userPaused) {
      _userPaused = false;
      _setScreen(true);
      _send('play');
      _flash(Icons.play_arrow);
    } else {
      _userPaused = true;
      _setScreen(false);
      _send('pause');
      _flash(Icons.pause);
    }
  }

  void _doubleTapLike() {
    widget.onDoubleTapLike?.call();
    _burstTimer?.cancel();
    setState(() => _burst = true);
    _burstTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _burst = false);
    });
  }

  // Old reel long-press while playing = 2x; release restores 1x.
  void _setFast(bool on) {
    if (on == _fast) return;
    if (on && _userPaused) return;
    _fast = on;
    _send('setSpeed', {'speed': on ? 2.0 : 1.0});
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _routeAnim?.removeListener(_onRouteAnim);
    _setScreen(false); // leaving reels: normal timeout returns
    reelMuted.removeListener(_onMuteChanged);
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _flashTimer?.cancel();
    _burstTimer?.cancel();
    if (_fast) _send('setSpeed', {'speed': 1.0});
    // Leaving the page/tab: pause explicitly, then native
    // PlatformView.dispose() stops + releases the player.
    _send('pause');
    _viewCh = null;
    super.dispose();
  }

  String _fmt(int ms) {
    final int sec = ms ~/ 1000;
    final int m = sec ~/ 60;
    final int r = sec % 60;
    return '$m:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    if (isHardAdStreamUrl(widget.url)) {
      // Ad-network reel URL: never mount the player on it; the
      // poster underneath stays, same honest chip as a failure.
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: 54),
          child: Chip(
            avatar: const Icon(Icons.error_outline, size: 16),
            label: Text(tr('Inline did not play — tap Play')),
          ),
        ),
      );
    }
    if (_failed) {
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: 54),
          child: Chip(
            avatar: const Icon(Icons.error_outline, size: 16),
            label: Text(tr('Inline did not play — tap Play')),
          ),
        ),
      );
    }
    if (_leaving) {
      // Leaving frames only (85): never the fixed platform view.
      return ColoredBox(
        color: Colors.black,
        child: widget.posterUrl.isEmpty
            ? const SizedBox.expand()
            : Image(
                image: ResizeImage(
                    RacingDiskImage(<DiskImage>[
                      DiskImage(widget.posterUrl,
                          headers: <String, String>{
                            'Referer': widget.referer.startsWith('http')
                                ? widget.referer
                                : 'https://javtiful.com/shorts'
                          }),
                    ]),
                    width: 720),
                fit: widget.actualRatio ? BoxFit.contain : BoxFit.cover,
                errorBuilder: (_, __, ___) => const SizedBox.expand()),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        AndroidView(
          key: ValueKey<String>(widget.url),
          viewType: 'onair/inline',
          creationParams: <String, dynamic>{
            'url': widget.url,
            'referer': _cleanReferer(widget.referer),
            'muted': _muted,
            'loop': true,
            // Creation-time aspect: native applies it before the
            // first frame, so no centre-crop flash then jump.
            'aspect': widget.actualRatio ? 'fit' : 'fill',
            'videoWidth': widget.videoWidth,
            'videoHeight': widget.videoHeight,
            'reelCache': widget.cacheMedia,
          },
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: (int id) {
            _viewCh = MethodChannel('onair/inline_$id');
            _send('setMuted', {'muted': _muted});
            // Pause-before-view-existed must not desync: native
            // autoplay would otherwise start audio while the
            // user paused, another page covers us, or the app
            // is backgrounded (pause sent to a null channel
            // was lost).
            if (_userPaused || _pausedAway || _backgrounded) {
              _send('pause');
            }
            _tick();
          },
        ),
        if (widget.posterUrl.isNotEmpty &&
            !_userPaused &&
            _posMs == 0 &&
            !(_playingTicks >= 2 && _durMs > 0 && _videoW > 0 && _videoH > 0))
          Positioned.fill(
            // Opaque black backing: a contain poster alone is
            // transparent in the letterbox bands, so the
            // native surface's first (pre-crop, stretched)
            // frame showed around it — the fullscreen blink
            // on swipe (Ruposh 2026-12-28). Poster + black
            // cover the whole frame until metadata + playing.
            child: ColoredBox(
              color: Colors.black,
              child: IgnorePointer(
              // Racing provider: one transient retry inside, so a
              // single dropped thumbnail download does not leave
              // the black native surface bare while buffering.
              child: Image(
                  image: ResizeImage(
                      RacingDiskImage(<DiskImage>[
                        DiskImage(widget.posterUrl,
                            headers: <String, String>{
                              'Referer': widget.referer.startsWith('http')
                                  ? widget.referer
                                  : 'https://javtiful.com/shorts'
                            }),
                      ]),
                      width: 720),
                  fit: widget.actualRatio ? BoxFit.contain : BoxFit.cover,
                  errorBuilder: (_, __, ___) =>
                      const SizedBox.shrink()),
              ),
            ),
          ),
        // Old reel gestures: single tap play/pause (flash icon),
        // double-tap like-ON + heart burst, long-press 2x speed.
        // Tap recognizers only, so vertical PageView swipe still
        // wins the gesture arena; a moving long-press cancels to
        // the swipe instead of holding 2x.
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.feedMode
                ? _toggleFeedMute
                : widget.tapToMute
                    ? () => reelMuted.value = !reelMuted.value
                    : _togglePlay,
            // Feed double-tap = pause/play (like stays on the
            // card heart); reels keep double-tap like + burst.
            onDoubleTap: widget.feedMode ? _togglePlay : _doubleTapLike,
            onLongPressStart: (_) => _setFast(true),
            onLongPressEnd: (_) => _setFast(false),
            onLongPressCancel: () => _setFast(false),
            child: const SizedBox.expand(),
          ),
        ),
        if (_flashIcon != null)
          Center(
            child: Container(
              width: 76,
              height: 76,
              decoration: const BoxDecoration(
                  color: Colors.black45, shape: BoxShape.circle),
              child: Icon(_flashIcon, color: Colors.white, size: 44),
            ),
          ),
        if (_burst)
          const Center(
            child: Icon(Icons.favorite,
                color: Color(0xFFFF2436),
                size: 96,
                shadows: <Shadow>[
                  Shadow(color: Colors.black54, blurRadius: 18)
                ]),
          ),
        if (_fast)
          Positioned(
            top: MediaQuery.of(context).padding.top + 54,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(99)),
                child: const Text('2×',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w900)),
              ),
            ),
          ),
        if (!_playing && !_userPaused)
          const Center(
            child: SizedBox(
              width: 34,
              height: 34,
              child: CircularProgressIndicator(
                  strokeWidth: 3, color: Colors.white),
            ),
          ),
        if (widget.feedMode)
          Positioned(
            right: 10,
            bottom: MediaQuery.of(context).padding.bottom + 46,
            child: IgnorePointer(
              child: Container(
                width: 30,
                height: 30,
                decoration: const BoxDecoration(
                    color: Colors.black54, shape: BoxShape.circle),
                child: Icon(
                    _feedMuted ? Icons.volume_off : Icons.volume_up,
                    color: Colors.white,
                    size: 17),
              ),
            ),
          ),
        if (_durMs > 0)
          Positioned(
            left: widget.compactProgress ? 6 : 10,
            right: widget.compactProgress ? 6 : 10,
            // Compact (JAV Shorts, Ruposh 2026-12-27): BELOW
            // the title/profile overlay, clear of the system
            // gesture inset so the thumb can actually be
            // grabbed — flush-at-0 sat in the gesture/nav zone
            // and could not be seeked. 36dp tall seek row.
            bottom: widget.compactProgress
                ? MediaQuery.of(context).padding.bottom + 4
                : MediaQuery.of(context).padding.bottom,
            child: SizedBox(
              height: widget.compactProgress ? 36 : null,
              child: Row(
              children: <Widget>[
                Text(_fmt(_posMs),
                    style:
                        const TextStyle(color: Colors.white70, fontSize: 11)),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: widget.compactProgress ? 4 : 3,
                      activeTrackColor: const Color(0xFFE50914),
                      inactiveTrackColor: Colors.white30,
                      thumbColor: const Color(0xFFE50914),
                      thumbShape: RoundSliderThumbShape(
                          enabledThumbRadius:
                              widget.compactProgress ? 8 : 6),
                      overlayShape: RoundSliderOverlayShape(
                          overlayRadius: widget.compactProgress ? 18 : 12),
                    ),
                    child: Slider(
                      value: _posMs.clamp(0, _durMs).toDouble(),
                      max: _durMs.toDouble(),
                      onChangeStart: (_) => _dragging = true,
                      onChanged: (double v) =>
                          setState(() => _posMs = v.toInt()),
                      onChangeEnd: (double v) {
                        _dragging = false;
                        _send('seekTo', {'positionMs': v.toInt()});
                      },
                    ),
                  ),
                ),
                Text(_fmt(_durMs),
                    style:
                        const TextStyle(color: Colors.white70, fontSize: 11)),
              ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Adult PIN sync (Ruposh 2026-12-25): the PIN hash + recovery
/// question/answer hash live in Firestore adultPins/{uid}, written
/// and read only by the signed-in owner (native Chat.kt re-checks
/// the live Firebase user; the plain PIN/answer never leave the
/// phone). Guest / signed-out: null/false, local PIN only, so a
/// data clear loses a guest PIN — Settings says so in the popup.
/// Load is TRI-STATE (Ruposh 2026-12-25 must-fix): the map
/// always carries 'state' = found|none|error|guest. Only a
/// definitive server answer that no doc exists is 'none' -- the
/// only state where a local PIN may be uploaded or a new PIN
/// set. Offline / rules-not-pasted / timeout / native-not-ready
/// are 'error', never 'none', so a load failure can neither
/// bypass the saved PIN with a fresh set nor overwrite it (or
/// another account's) with a local one.
Future<Map> adultPinLoad() async {
  if (authMode.value != 'google' || profileEmail.value.trim().isEmpty) {
    return <String, Object?>{'state': 'guest'};
  }
  try {
    final Map? r = await _ch
        .invokeMethod<Map>('adultPinLoad')
        .timeout(const Duration(seconds: 10));
    if (r == null) return <String, Object?>{'state': 'error'};
    final String state = '${r['state'] ?? ''}';
    if (state == 'found' && r['found'] == true) return r;
    if (state == 'none') return <String, Object?>{'state': 'none'};
    // 'error', or an old native build answering found:false with
    // no state: fail closed, never treat as definitively-none.
    return <String, Object?>{'state': 'error'};
  } catch (_) {
    return <String, Object?>{'state': 'error'};
  }
}

Future<bool> adultPinSave(
    String pinHash, String recoveryQ, String recoveryAHash) async {
  if (authMode.value != 'google' || profileEmail.value.trim().isEmpty) {
    return false;
  }
  try {
    return await _ch.invokeMethod<bool>('adultPinSave', {
          'value': jsonEncode({
            'pinHash': pinHash,
            'recoveryQ': recoveryQ,
            'recoveryAHash': recoveryAHash,
          })
        }).timeout(const Duration(seconds: 10)) ??
        false;
  } catch (_) {
    return false;
  }
}

/// Exclusive follow/like/save by email (Ruposh 2026-12-27
/// part 3): Firestore exclusiveMarks/{uid} via native Chat.kt.
/// Load is tri-state like adultPinLoad: found|none|error|guest.
/// Guest (not google-signed-in) never loads or saves -- guests
/// cannot follow. Same-email login after an app-data clear
/// restores the lists from the server copy.
Future<Map> exclusiveMarksLoad() async {
  if (authMode.value != 'google' || profileEmail.value.trim().isEmpty) {
    return <String, Object?>{'state': 'guest'};
  }
  try {
    final Map? r = await _ch
        .invokeMethod<Map>('exclusiveMarksLoad')
        .timeout(const Duration(seconds: 10));
    if (r == null) return <String, Object?>{'state': 'error'};
    final String state = '${r['state'] ?? ''}';
    if (state == 'found' || state == 'none' || state == 'guest') {
      return r;
    }
    return <String, Object?>{'state': 'error'};
  } catch (_) {
    return <String, Object?>{'state': 'error'};
  }
}

Future<bool> exclusiveMarksSave(List<String> followed,
    List<String> liked, List<String> saved,
    [List<String> reposted = const <String>[]]) async {
  if (authMode.value != 'google' || profileEmail.value.trim().isEmpty) {
    return false;
  }
  try {
    return await _ch.invokeMethod<bool>('exclusiveMarksSave', {
          'value': jsonEncode({
            'followed': followed,
            'liked': liked,
            'saved': saved,
            'reposted': reposted,
          })
        }).timeout(const Duration(seconds: 10)) ??
        false;
  } catch (_) {
    return false;
  }
}

/// Firebase ID token for community upload; null when signed out.
Future<String?> chatToken() async {
  try {
    return await _ch.invokeMethod<String>('chatToken');
  } catch (_) {
    return null;
  }
}

// --- Downloads (native engine: Downloads.kt + DownloadService.kt) ---
// Every call is guarded: on a build without the engine the list is
// empty and starting a download reports honestly instead of crashing.

/// Native download rows: id,url,name,ext,state,total,done,speed,
/// error,out,progress (0..1, -1 unknown). Newest first.
Future<List<Map>> dlList() async {
  try {
    final r = await _ch.invokeMethod<List>('dlList');
    return [for (final e in r ?? const []) if (e is Map) e];
  } catch (_) {
    return [];
  }
}

/// Probe + start a direct-file/HLS download. Returns {ok,error?,id?};
/// landing pages (HTML) are refused — open those in the browser.
/// Save photo bytes to Pictures/Onair (Mitaku download: the
/// image only arrives via the native jar, no URL download).
Future<bool> savePhotoBytes(
    Uint8List bytes, String name, String ext) async {
  if (bytes.isEmpty || bytes.length > 25 * 1024 * 1024) return false;
  try {
    return await _ch.invokeMethod<bool>('savePhotoBytes', {
          'bytes': bytes,
          'name': name.length > 120 ? name.substring(0, 120) : name,
          'ext': ext.length > 10 ? ext.substring(0, 10) : ext,
        }) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<Map> dlAdd(String url, String name, String ext,
    {String referer = ''}) async {
  final String cleanUrl = url.trim();
  if (cleanUrl.length > 8192 ||
      !_isWebUrl(cleanUrl) ||
      isHardAdStreamUrl(cleanUrl)) {
    return {'ok': false, 'error': tr('Not a direct download link')};
  }
  try {
    final r = await _ch.invokeMethod<Map>('dlAdd', {
      'url': cleanUrl,
      'name': name.length > 300 ? name.substring(0, 300) : name,
      'ext': ext.length > 10 ? ext.substring(0, 10) : ext,
      'referer': _cleanReferer(referer)
    });
    return r ?? {'ok': false, 'error': tr('Download did not start')};
  } catch (_) {
    return {'ok': false, 'error': tr('Download engine is not in this build')};
  }
}

/// action: pause | resume | remove | clearFinished | pauseAll | startAll
Future<void> dlAction(String action, [int id = 0]) async {
  const Set<String> allowed = <String>{
    'pause', 'resume', 'remove', 'clearFinished', 'pauseAll', 'startAll'
  };
  if (!allowed.contains(action)) return;
  try {
    await _ch.invokeMethod('dlAction', {'action': action, 'id': id});
  } catch (_) {}
}

/// Wipes every pref file natively, including dynamic keys the Dart
/// key list cannot enumerate (mangaPage:*, mangaOcr:*, chat name_*)
/// and the browser history/bookmarks file. Clear-all used to leave
/// those behind while claiming everything was deleted.
Future<void> clearAllPrefs() async {
  try {
    await _ch.invokeMethod('clearPrefs');
  } catch (e) {
    if (kDebugMode) debugPrint('clearPrefs failed: $e');
  }
}

String? _filesDir;

/// App-private persistent directory (filesDir), NOT systemTemp:
/// Android may wipe the temp/cache dir at any time, which kept
/// deleting the EPG guide cache between launches.
Future<String?> appFilesDir() async {
  if (_filesDir != null) return _filesDir;
  try {
    final dir = await _ch.invokeMethod<String>('filesDir');
    if (dir != null && dir.startsWith('/')) return _filesDir = dir;
  } catch (_) {}
  return null;
}

Future<String?> getPref(String key) async {
  if (key.isEmpty || key.length > 256) return null;
  try {
    return await _ch.invokeMethod<String>('get', {'key': key});
  } catch (_) {
    return null;
  }
}

/// Fire-and-forget from many onChanged handlers: a channel failure
/// must not surface as an unhandled async error.
Future<void> setPref(String key, String value) async {
  if (key.isEmpty || key.length > 256) return;
  try {
    await _ch.invokeMethod('set', {'key': key, 'value': value});
  } catch (e) {
    if (kDebugMode) debugPrint('setPref $key failed: $e');
  }
}
