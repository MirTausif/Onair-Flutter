// Onair voice input — offline speech-to-text (TinyASR).
//
// One shared engine + one shared mic component for every chat input
// and search bar in the app. Speech is recognised on the phone by
// TinyASR (github.com/dkaraush/tinyasr, Apache License 2.0; voice
// activity detection by Silero VAD, MIT). Audio never leaves the
// device; only the text the user chooses to send/search leaves, the
// same as typed text.
//
// No language pack is bundled in the APK. First use: the user picks
// the language they speak, that one pack (~29-37 MB) downloads once
// from the official TelegramMessenger Hugging Face org, then voice
// input works offline. Packs can be added/deleted in Settings.
//
// Native side: TinyAsrChannel.kt + tinyasr_jni.c (repo root), built
// into libtinyasr_jni.so by .github/workflows/build.yml.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bridge.dart' show getPref, setPref;
import 'i18n.dart' show language, tr;
import 'theme.dart' show LiquidGlass;

// ---------------------------------------------------------------------------
// Language packs
// ---------------------------------------------------------------------------

class VoiceLanguage {
  const VoiceLanguage({
    required this.code,
    required this.name,
    required this.nativeName,
    required this.packFile,
    required this.packMb,
  });

  /// Language code handed to the recogniser for one session.
  final String code;
  final String name;
  final String nativeName;

  /// Uncompressed pack file name on disk (downloaded as .gz).
  final String packFile;

  /// Approximate download size, for the picker label.
  final int packMb;
}

/// Spoken languages offered in the picker. Several languages can share
/// one pack file (Hindi/Urdu/Marathi); the pack downloads once.
const voiceLanguages = <VoiceLanguage>[
  VoiceLanguage(
      code: 'bn',
      name: 'Bengali',
      nativeName: 'বাংলা',
      packFile: 'bn.tzf',
      packMb: 34),
  VoiceLanguage(
      code: 'en',
      name: 'English',
      nativeName: 'English',
      packFile: 'en-es-it-pt.tzf',
      packMb: 31),
  VoiceLanguage(
      code: 'hi',
      name: 'Hindi',
      nativeName: 'हिन्दी',
      packFile: 'hi-mr-ur.tzf',
      packMb: 30),
  VoiceLanguage(
      code: 'ur',
      name: 'Urdu',
      nativeName: 'اردو',
      packFile: 'hi-mr-ur.tzf',
      packMb: 30),
  VoiceLanguage(
      code: 'mr',
      name: 'Marathi',
      nativeName: 'मराठी',
      packFile: 'hi-mr-ur.tzf',
      packMb: 30),
  VoiceLanguage(
      code: 'ja',
      name: 'Japanese',
      nativeName: '日本語',
      packFile: 'ja.tzf',
      packMb: 37),
  VoiceLanguage(
      code: 'ar',
      name: 'Arabic',
      nativeName: 'العربية',
      packFile: 'ar.tzf',
      packMb: 30),
];

VoiceLanguage? voiceLanguageByCode(String? code) {
  for (final l in voiceLanguages) {
    if (l.code == code) return l;
  }
  return null;
}

const _hfBase =
    'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models';
const _vadFile = 'silero_vad.onnx';
const _vadMb = 2;

/// Pack storage + one-time download. A pack counts as ready only when
/// the fully downloaded, gunzipped file is in place under its final
/// name; partial downloads live in .part files and are never used.
class VoicePackStore {
  VoicePackStore._();
  static final VoicePackStore instance = VoicePackStore._();

  static const _channel = MethodChannel('onair/tinyasr');
  Directory? _dir;

  Future<Directory> dir() async {
    final cached = _dir;
    if (cached != null) return cached;
    String? path;
    try {
      path = await _channel.invokeMethod<String>('storageDir');
    } catch (_) {
      path = null;
    }
    final d = Directory(path ?? '${Directory.systemTemp.path}/tinyasr');
    if (!await d.exists()) await d.create(recursive: true);
    return _dir = d;
  }

  Future<File> packFile(VoiceLanguage lang) async =>
      File('${(await dir()).path}/${lang.packFile}');

  Future<File> vadFile() async => File('${(await dir()).path}/$_vadFile');

  Future<bool> _ready(File f, int minBytes) async {
    try {
      return await f.exists() && await f.length() >= minBytes;
    } catch (_) {
      return false;
    }
  }

  /// Pack + VAD both present and plausibly complete.
  Future<bool> isReady(VoiceLanguage lang) async {
    return await _ready(await packFile(lang), 10 * 1024 * 1024) &&
        await _ready(await vadFile(), 512 * 1024);
  }

  Future<int> packBytes(VoiceLanguage lang) async {
    final f = await packFile(lang);
    try {
      return await f.exists() ? await f.length() : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> deletePack(VoiceLanguage lang) async {
    // Shared pack (hi/ur/mr): deleting removes it for all three.
    final f = await packFile(lang);
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
    final part = File('${f.path}.gz.part');
    try {
      if (await part.exists()) await part.delete();
    } catch (_) {}
  }

  /// Download VAD (once) + this language's pack, reporting 0..1.
  /// Resumes a partial .gz with a Range request when the server
  /// allows it; otherwise restarts cleanly. Throws [VoiceException]
  /// with a user-readable message on failure; nothing half-written
  /// is ever renamed into place.
  final Map<String, Future<void>> _inFlight = {};

  Future<void> download(
    VoiceLanguage lang, {
    required void Function(double progress, String label) onProgress,
  }) {
    // Serialize per pack: dismissing and reopening the sheet must
    // never run two writers on the same .part file.
    // One global lock: every download also fetches the shared
    // VAD file, so per-pack locking is not enough.
    final running = _inFlight['all'];
    if (running != null) {
      return running.then((_) => download(lang, onProgress: onProgress));
    }
    final future = _download(lang, onProgress: onProgress);
    _inFlight['all'] = future;
    return future.whenComplete(() => _inFlight.remove('all'));
  }

  Future<void> _download(
    VoiceLanguage lang, {
    required void Function(double progress, String label) onProgress,
  }) async {
    final vad = await vadFile();
    if (!await _ready(vad, 512 * 1024)) {
      await _downloadGz(
        '$_hfBase/$_vadFile.gz',
        vad,
        minBytes: 512 * 1024,
        onProgress: (p) => onProgress(p * 0.05, tr('Voice engine')),
      );
    }
    final pack = await packFile(lang);
    if (!await _ready(pack, 10 * 1024 * 1024)) {
      await _downloadGz(
        '$_hfBase/${lang.packFile}.gz',
        pack,
        minBytes: 10 * 1024 * 1024,
        onProgress: (p) =>
            onProgress(0.05 + p * 0.95, lang.nativeName),
      );
    }
    onProgress(1, lang.nativeName);
  }

  Future<void> _downloadGz(
    String url,
    File target, {
    required int minBytes,
    required void Function(double progress) onProgress,
  }) async {
    final part = File('${target.path}.gz.part');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      var existing = 0;
      try {
        if (await part.exists()) existing = await part.length();
      } catch (_) {}
      final request = await client.getUrl(Uri.parse(url));
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      var response = await request.close();
      if (response.statusCode == 416 && existing > 0) {
        // Part is already complete or stale: drop it and retry
        // fresh once instead of wedging on 416 forever.
        await response.drain<void>().catchError((_) {});
        try {
          await part.delete();
        } catch (_) {}
        existing = 0;
        final retry = await client.getUrl(Uri.parse(url));
        response = await retry.close();
      }
      var resumed = existing > 0 &&
          response.statusCode == HttpStatus.partialContent;
      if (resumed) {
        final range =
            response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        if (!range.startsWith('bytes $existing-')) {
          // Server resumed from the wrong offset: drop the part
          // and retry fresh once instead of wedging forever.
          await response.drain<void>().catchError((_) {});
          try {
            await part.delete();
          } catch (_) {}
          existing = 0;
          resumed = false;
          final retry = await client.getUrl(Uri.parse(url));
          response = await retry.close();
        }
      }
      if (response.statusCode != HttpStatus.ok && !resumed) {
        throw VoiceException(
            '${tr('Download failed')} (${response.statusCode}). '
            '${tr('Check your connection and try again.')}');
      }
      if (!resumed) existing = 0;
      final total = response.contentLength > 0
          ? existing + response.contentLength
          : -1;
      final sink = part.openWrite(
          mode: resumed ? FileMode.append : FileMode.write);
      var received = existing;
      try {
        await for (final chunk
            in response.timeout(const Duration(seconds: 30))) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) {
            onProgress((received / total).clamp(0.0, 1.0));
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (total > 0 && received != total) {
        throw VoiceException(
            '${tr('Download was interrupted.')} '
            '${tr('Tap again to resume.')}');
      }
      // Gunzip into a temp file, verify, then rename into place.
      final tmp = File('${target.path}.tmp');
      final out = tmp.openWrite();
      try {
        await part.openRead().transform(gzip.decoder).pipe(out);
      } catch (_) {
        try {
          await tmp.delete();
        } catch (_) {}
        try {
          await part.delete();
        } catch (_) {}
        throw VoiceException(
            '${tr('The downloaded pack was damaged.')} '
            '${tr('Please download it again.')}');
      }
      if (!await _ready(tmp, minBytes)) {
        try {
          await tmp.delete();
        } catch (_) {}
        try {
          await part.delete();
        } catch (_) {}
        throw VoiceException(
            '${tr('The downloaded pack was incomplete.')} '
            '${tr('Please download it again.')}');
      }
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
      try {
        await part.delete();
      } catch (_) {}
    } on VoiceException {
      rethrow;
    } catch (_) {
      throw VoiceException(
          '${tr('Download failed.')} '
          '${tr('Check your connection and try again.')}');
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> selectedCode() => getPref('voiceLang');

  Future<void> select(String code) => setPref('voiceLang', code);
}

class VoiceException implements Exception {
  VoiceException(this.message);
  final String message;
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Engine (Dart side of TinyAsrChannel.kt)
// ---------------------------------------------------------------------------

class VoiceTranscript {
  const VoiceTranscript(this.committed, this.partial);
  final String committed;
  final String partial;
  String get full => [committed, partial]
      .where((s) => s.trim().isNotEmpty)
      .join(' ')
      .trim();
}

class VoiceEngine {
  VoiceEngine._();
  static final VoiceEngine instance = VoiceEngine._();

  static const _channel = MethodChannel('onair/tinyasr');
  static const _events = EventChannel('onair/tinyasr/events');

  StreamSubscription<dynamic>? _sub;
  String _committed = '';
  String _partial = '';

  final transcript = ValueNotifier<VoiceTranscript>(
      const VoiceTranscript('', ''));
  final level = ValueNotifier<double>(0);
  final listening = ValueNotifier<bool>(false);
  final playingNoteUrl = ValueNotifier<String?>(null);

  /// Fired once when the native side sends the final events.
  Completer<VoiceTranscript>? _finalWaiter;

  Future<bool> available() async {
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> hasPermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  void _ensureEventListener() {
    _sub ??= _events.receiveBroadcastStream().listen(
      (dynamic raw) {
        if (raw is! Map) return;
        switch (raw['type']) {
          case 'level':
            level.value =
                (raw['value'] as num?)?.toDouble().clamp(0.0, 1.0) ?? 0;
          case 'events':
            _applyEvents(raw['json'] as String?);
          case 'final':
            // Do not clear _partial: finish may deliver the last
            // words as a partial event; commit/replace clear it.
            _applyEvents(raw['json'] as String?);
            listening.value = false;
            final waiter = _finalWaiter;
            _finalWaiter = null;
            waiter?.complete(transcript.value);
          case 'playState':
            playingNoteUrl.value =
                raw['playing'] == true ? raw['url'] as String? : null;
          case 'error':
            listening.value = false;
            final waiter = _finalWaiter;
            _finalWaiter = null;
            waiter?.complete(transcript.value);
        }
      },
      onError: (_) {
        listening.value = false;
      },
    );
  }

  void _applyEvents(String? json) {
    if (json == null || json.isEmpty || json == '[]') return;
    try {
      final events = jsonDecode(json) as List;
      for (final e in events) {
        if (e is! Map) continue;
        switch (e['type']) {
          case 'commit':
            final words = _wordsText(e['words']);
            if (words.isNotEmpty) {
              _committed = _committed.isEmpty
                  ? words
                  : '$_committed $words';
            }
            _partial = '';
          case 'partial':
            final open = _wordsText(e['open']);
            final tail = _wordsText(e['tail']);
            _partial = [open, tail]
                .where((s) => s.isNotEmpty)
                .join(' ')
                .replaceAll(RegExp(r'\s*\.\.\.$'), '');
          case 'replace':
            final words = _wordsText(e['words']);
            if (words.isNotEmpty) _committed = words;
            _partial = '';
        }
      }
      _publish();
    } catch (_) {
      // A malformed event must never break dictation.
    }
  }

  String _wordsText(dynamic words) {
    if (words is! List) return '';
    final parts = <String>[];
    for (final w in words) {
      if (w is Map && w['text'] is String) {
        final t = (w['text'] as String).trim();
        if (t.isNotEmpty) parts.add(t);
      }
    }
    return parts.join(' ');
  }

  void _publish() {
    transcript.value =
        VoiceTranscript(_committed.trim(), _partial.trim());
  }

  /// Load the model for [lang] (seconds the first time). The pack
  /// must already be downloaded.
  Future<void> prepare(VoiceLanguage lang) async {
    final store = VoicePackStore.instance;
    final pack = await store.packFile(lang);
    final vad = await store.vadFile();
    try {
      await _channel.invokeMethod<bool>('prepare', {
        'packPath': pack.path,
        'vadPath': vad.path,
      });
    } on PlatformException catch (e) {
      throw VoiceException(e.message ?? tr('Voice pack could not load.'));
    }
  }

  /// Start listening. Throws [VoiceException] with code PERMISSION
  /// in [VoiceException.message] prefix when mic permission is
  /// missing (the native side has already shown the system prompt).
  Future<void> start(VoiceLanguage lang, {String? contextHint}) async {
    _ensureEventListener();
    final store = VoicePackStore.instance;
    final pack = await store.packFile(lang);
    final vad = await store.vadFile();
    _committed = '';
    _partial = '';
    _publish();
    level.value = 0;
    _finalWaiter = Completer<VoiceTranscript>();
    try {
      await _channel.invokeMethod<bool>('start', {
        'lang': lang.code,
        'context': contextHint,
        'packPath': pack.path,
        'vadPath': vad.path,
      });
      listening.value = true;
    } on PlatformException catch (e) {
      _finalWaiter = null;
      if (e.code == 'PERMISSION') {
        throw const VoicePermissionException();
      }
      throw VoiceException(e.message ?? tr('Voice input could not start.'));
    }
  }

  /// Stop and return the final transcript.
  Future<VoiceTranscript> stop() async {
    final waiter = _finalWaiter;
    try {
      await _channel.invokeMethod<bool>('stop');
    } catch (_) {}
    if (waiter == null) return transcript.value;
    return waiter.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => transcript.value,
    );
  }

  Future<void> cancel() async {
    final waiter = _finalWaiter;
    _finalWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(const VoiceTranscript('', ''));
    }
    listening.value = false;
    try {
      await _channel.invokeMethod<bool>('cancel');
    } catch (_) {}
    _committed = '';
    _partial = '';
    _publish();
  }

  /// Free the model (~100-120 MB RAM). Called when the last mic
  /// component leaves the screen.
  Future<void> unload() async {
    if (listening.value) await cancel();
    try {
      await _channel.invokeMethod<bool>('unload');
    } catch (_) {}
  }

  /// Transcribe a recorded audio file (voice note) on device.
  Future<String> transcribeFile(
    String path,
    VoiceLanguage lang, {
    String? contextHint,
  }) async {
    final store = VoicePackStore.instance;
    final pack = await store.packFile(lang);
    final vad = await store.vadFile();
    try {
      final text = await _channel.invokeMethod<String>('transcribeFile', {
        'path': path,
        'packPath': pack.path,
        'vadPath': vad.path,
        'lang': lang.code,
        'context': contextHint,
      });
      return (text ?? '').trim();
    } on PlatformException catch (e) {
      throw VoiceException(e.message ?? tr('Could not transcribe.'));
    }
  }

  // -- Community voice notes (record / play) ----------------------

  Future<void> recordNoteStart() async {
    _ensureEventListener();
    try {
      await _channel.invokeMethod<bool>('recordNoteStart');
    } on PlatformException catch (e) {
      if (e.code == 'PERMISSION') throw const VoicePermissionException();
      throw VoiceException(e.message ?? tr('Voice input could not start.'));
    }
  }

  /// Returns (path, seconds, bytes) of the recorded .m4a file.
  Future<({String path, int seconds, int bytes})> recordNoteStop() async {
    try {
      final r = await _channel
          .invokeMapMethod<String, dynamic>('recordNoteStop');
      return (
        path: r?['path'] as String? ?? '',
        seconds: (r?['seconds'] as num?)?.toInt() ?? 0,
        bytes: (r?['bytes'] as num?)?.toInt() ?? 0,
      );
    } on PlatformException catch (e) {
      throw VoiceException(e.message ?? tr('Voice message was too short.'));
    }
  }

  Future<double> noteLevel() async {
    try {
      return await _channel.invokeMethod<double>('noteLevel') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> recordNoteCancel() async {
    try {
      await _channel.invokeMethod<bool>('recordNoteCancel');
    } catch (_) {}
  }

  Future<void> playNote(String url) async {
    _ensureEventListener();
    try {
      await _channel.invokeMethod<bool>('playNote', {'url': url});
    } on PlatformException catch (e) {
      throw VoiceException(
          e.message ?? tr('Voice message could not play.'));
    }
  }

  Future<void> stopNote() async {
    try {
      await _channel.invokeMethod<bool>('stopNote');
    } catch (_) {}
    playingNoteUrl.value = null;
  }

  Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod<bool>('openAppSettings');
    } catch (_) {}
  }
}

class VoicePermissionException implements Exception {
  const VoicePermissionException();
}

// ---------------------------------------------------------------------------
// Mic icon (drawn, Apple-style: capsule + arc + stem, round caps)
// ---------------------------------------------------------------------------

class VoiceMicIcon extends StatelessWidget {
  const VoiceMicIcon({super.key, this.size = 20, this.color});
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Theme.of(context).colorScheme.onSurface;
    return CustomPaint(
      size: Size(size, size),
      painter: _MicPainter(c),
    );
  }
}

class _MicPainter extends CustomPainter {
  _MicPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    // Capsule body.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(9 * s, 2.8 * s, 15 * s, 13.5 * s),
        Radius.circular(3 * s),
      ),
      paint,
    );
    // Cradle arc.
    final arc = Path()
      ..moveTo(5.5 * s, 11 * s)
      ..arcToPoint(Offset(18.5 * s, 11 * s),
          radius: Radius.circular(6.5 * s), clockwise: false);
    canvas.drawPath(arc, paint);
    // Stem + foot.
    canvas.drawLine(Offset(12 * s, 17.5 * s), Offset(12 * s, 20.4 * s), paint);
    canvas.drawLine(Offset(8.8 * s, 20.8 * s), Offset(15.2 * s, 20.8 * s), paint);
  }

  @override
  bool shouldRepaint(_MicPainter old) => old.color != color;
}

// ---------------------------------------------------------------------------
// Shared mic button + listening card
// ---------------------------------------------------------------------------

enum VoiceMode { chat, search }

/// Drop-in mic for any chat input or search bar.
///
/// Chat: confirmed text lands in [controller] editable, never sent.
/// Search: confirmed text lands in [controller], then [onSearch]
/// runs (the same path typed search uses). [contextHint] biases
/// recognition toward expected words (actress names, codes, titles).
class VoiceMicButton extends StatefulWidget {
  const VoiceMicButton({
    super.key,
    required this.controller,
    this.mode = VoiceMode.chat,
    this.contextHint,
    this.onSearch,
    this.size = 36,
    this.iconSize = 20,
  });

  final TextEditingController controller;
  final VoiceMode mode;
  final String? contextHint;
  final void Function(String text)? onSearch;
  final double size;
  final double iconSize;

  @override
  State<VoiceMicButton> createState() => _VoiceMicButtonState();
}

class _VoiceMicButtonState extends State<VoiceMicButton> {
  static int _alive = 0;
  static Timer? _unloadTimer;
  static bool _cardOpen = false;

  OverlayEntry? _overlay;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _alive++;
    _unloadTimer?.cancel();
  }

  @override
  void dispose() {
    if (_busy && _overlay == null) _cardOpen = false;
    _closeOverlay(cancel: true);
    _alive--;
    if (_alive <= 0) {
      // Last mic left the screen: free the model RAM shortly after
      // (a quick tab switch back reuses it instead of reloading).
      _unloadTimer?.cancel();
      _unloadTimer = Timer(const Duration(seconds: 3), () {
        if (_alive <= 0) VoiceEngine.instance.unload();
      });
    }
    super.dispose();
  }

  void _closeOverlay({bool cancel = false}) {
    // Only the button that opened the card cancels dictation;
    // disposing an unrelated mic must not kill another's session.
    if (_overlay != null) {
      _cardOpen = false;
      if (cancel) VoiceEngine.instance.cancel();
    }
    _overlay?.remove();
    _overlay = null;
    _busy = false;
  }

  Future<void> _tap() async {
    if (_busy || _overlay != null || _cardOpen) return;
    // Claim synchronously before any await: two mics tapped in
    // quick succession must not stack two sheets/cards.
    _cardOpen = true;
    _busy = true;
    try {
      final engine = VoiceEngine.instance;
      if (!await engine.available()) {
        _toast(tr('Voice input is not available on this device.'));
        return;
      }
      final store = VoicePackStore.instance;
      var lang = voiceLanguageByCode(await store.selectedCode());
      if (lang == null || !await store.isReady(lang)) {
        if (!mounted) return;
        lang = await showVoiceLanguageSheet(context);
        if (lang == null) return;
      }
      if (!mounted) return;
      _showCard(lang);
    } finally {
      if (_overlay == null) {
        _busy = false;
        _cardOpen = false;
      }
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  void _insert(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final controller = widget.controller;
    final selection = controller.selection;
    final current = controller.text;
    var start = selection.isValid ? selection.start : current.length;
    var end = selection.isValid ? selection.end : current.length;
    start = start.clamp(0, current.length);
    end = end.clamp(start, current.length);
    final before = current.substring(0, start);
    final after = current.substring(end);
    final needsSpace =
        before.isNotEmpty && !before.endsWith(' ') && !before.endsWith('\n');
    final needsTrail = after.isNotEmpty &&
        !after.startsWith(' ') &&
        !after.startsWith('\n');
    final inserted =
        '${needsSpace ? ' ' : ''}$trimmed${needsTrail ? ' ' : ''}';
    controller.value = TextEditingValue(
      text: '$before$inserted$after',
      selection:
          TextSelection.collapsed(offset: before.length + inserted.length),
    );
    if (widget.mode == VoiceMode.search) {
      widget.onSearch?.call(controller.text.trim());
    }
  }

  void _showCard(VoiceLanguage lang) {
    final overlay = Overlay.of(context);
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (context) => _VoiceCard(
        lang: lang,
        contextHint: widget.contextHint,
        onClose: () {
          entry.remove();
          _cardOpen = false;
          if (identical(_overlay, entry)) _overlay = null;
          _busy = false;
        },
        onConfirm: (text) {
          entry.remove();
          _cardOpen = false;
          if (identical(_overlay, entry)) _overlay = null;
          _busy = false;
          _insert(text);
        },
      ),
    );
    _overlay = entry;
    overlay.insert(entry);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Semantics(
      button: true,
      label: tr('Voice input'),
      child: GestureDetector(
        onTap: _tap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: widget.size,
          height: widget.size,
          child: Center(
            child: VoiceMicIcon(
              size: widget.iconSize,
              color: dark ? Colors.white : const Color(0xFF131313),
            ),
          ),
        ),
      ),
    );
  }
}

/// Claude-style listening card: springs up over the keyboard, live
/// transcript (partial words dimmed, settled words solid), waveform
/// bars reacting to voice level, cancel X / stop / white confirm.
class _VoiceCard extends StatefulWidget {
  const _VoiceCard({
    required this.lang,
    required this.contextHint,
    required this.onClose,
    required this.onConfirm,
  });

  final VoiceLanguage lang;
  final String? contextHint;
  final VoidCallback onClose;
  final void Function(String text) onConfirm;

  @override
  State<_VoiceCard> createState() => _VoiceCardState();
}

enum _CardPhase { preparing, listening, stopped, error }

class _VoiceCardState extends State<_VoiceCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spring;
  final _scroll = ScrollController();
  _CardPhase _phase = _CardPhase.preparing;
  String _error = '';
  bool _permission = false;
  int _generation = 0;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _spring = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    )..forward();
    VoiceEngine.instance.transcript.addListener(_onTranscript);
    _begin();
  }

  @override
  void dispose() {
    _closed = true;
    _generation++;
    VoiceEngine.instance.transcript.removeListener(_onTranscript);
    _spring.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onTranscript() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _begin() async {
    final gen = ++_generation;
    setState(() {
      _phase = _CardPhase.preparing;
      _error = '';
      _permission = false;
    });
    try {
      final engine = VoiceEngine.instance;
      await engine.prepare(widget.lang);
      if (_closed || gen != _generation) return;
      await engine.start(widget.lang, contextHint: widget.contextHint);
      if (_closed || gen != _generation) {
        // Cancelled/disposed while starting: never leave an
        // orphan microphone running without UI.
        await engine.cancel();
        return;
      }
      if (mounted) setState(() => _phase = _CardPhase.listening);
    } on VoicePermissionException {
      if (mounted) {
        setState(() {
          _phase = _CardPhase.error;
          _permission = true;
          _error = tr('Microphone permission is needed for voice input.');
        });
      }
    } on VoiceException catch (e) {
      if (mounted) {
        setState(() {
          _phase = _CardPhase.error;
          _error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _phase = _CardPhase.error;
          _error = tr('Voice input could not start.');
        });
      }
    }
  }

  Future<void> _stop() async {
    if (_phase != _CardPhase.listening) return;
    setState(() => _phase = _CardPhase.preparing);
    await VoiceEngine.instance.stop();
    if (mounted) setState(() => _phase = _CardPhase.stopped);
  }

  Future<void> _confirm() async {
    if (_closed) return;
    if (_phase == _CardPhase.listening) {
      setState(() => _phase = _CardPhase.preparing);
      final result = await VoiceEngine.instance.stop();
      if (_closed) return;
      widget.onConfirm(result.full);
    } else {
      widget.onConfirm(VoiceEngine.instance.transcript.value.full);
    }
  }

  Future<void> _cancel() async {
    if (_closed) return;
    _closed = true;
    _generation++;
    await VoiceEngine.instance.cancel();
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final transcript = VoiceEngine.instance.transcript.value;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    final spring = CurvedAnimation(
      parent: _spring,
      curve: Curves.easeOutBack,
      reverseCurve: Curves.easeIn,
    );
    return Positioned(
      left: 12,
      right: 12,
      bottom: keyboard + 12,
      child: FadeTransition(
        opacity: _spring,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 0.18),
            end: Offset.zero,
          ).animate(spring),
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1).animate(spring),
            alignment: Alignment.bottomCenter,
            child: LiquidGlass(
              radius: 28,
              blur: 18,
              child: Container(
                decoration: BoxDecoration(
                  color: dark
                      ? const Color(0xE61A1A1A)
                      : const Color(0xF2FFFFFF),
                  borderRadius: BorderRadius.circular(28),
                  border: Border.all(
                    color: dark
                        ? Colors.white.withValues(alpha: 0.14)
                        : Colors.black.withValues(alpha: 0.08),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.28),
                      blurRadius: 32,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        _PulsingDot(active: _phase == _CardPhase.listening),
                        const SizedBox(width: 8),
                        Text(
                          switch (_phase) {
                            _CardPhase.preparing => tr('Preparing…'),
                            _CardPhase.listening =>
                              '${tr('Listening')} · ${widget.lang.nativeName}',
                            _CardPhase.stopped => tr('Voice text'),
                            _CardPhase.error => tr('Voice input'),
                          },
                          style: TextStyle(
                            color: fg.withValues(alpha: 0.65),
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    AnimatedSize(
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                            minHeight: 44, maxHeight: 168),
                        child: _phase == _CardPhase.error
                            ? Text(
                                _error,
                                style: TextStyle(color: fg, fontSize: 16),
                              )
                            : SingleChildScrollView(
                                controller: _scroll,
                                child: RichText(
                                  text: TextSpan(
                                    style: TextStyle(
                                      color: fg,
                                      fontSize: 19,
                                      height: 1.35,
                                      fontWeight: FontWeight.w500,
                                    ),
                                    children: [
                                      if (transcript.committed.isEmpty &&
                                          transcript.partial.isEmpty)
                                        TextSpan(
                                          text: _phase ==
                                                  _CardPhase.preparing
                                              ? ''
                                              : tr('Say something…'),
                                          style: TextStyle(
                                              color:
                                                  fg.withValues(alpha: 0.4)),
                                        ),
                                      TextSpan(text: transcript.committed),
                                      if (transcript.partial.isNotEmpty)
                                        TextSpan(
                                          text:
                                              '${transcript.committed.isEmpty ? '' : ' '}${transcript.partial}',
                                          style: TextStyle(
                                              color:
                                                  fg.withValues(alpha: 0.45)),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        _RoundButton(
                          icon: Icons.close_rounded,
                          fg: fg,
                          filled: false,
                          onTap: _cancel,
                          semantic: tr('Cancel'),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _Waveform(
                            active: _phase == _CardPhase.listening,
                            color: fg,
                          ),
                        ),
                        const SizedBox(width: 10),
                        if (_phase == _CardPhase.error)
                          _RoundButton(
                            icon: Icons.refresh_rounded,
                            fg: fg,
                            filled: false,
                            onTap: _begin,
                            semantic: tr('Try again'),
                          )
                        else
                          _RoundButton(
                            icon: Icons.stop_rounded,
                            fg: fg,
                            filled: false,
                            onTap:
                                _phase == _CardPhase.listening ? _stop : null,
                            semantic: tr('Stop'),
                          ),
                        const SizedBox(width: 10),
                        _RoundButton(
                          icon: Icons.check_rounded,
                          fg: dark ? Colors.black : Colors.white,
                          filled: true,
                          fillColor:
                              dark ? Colors.white : const Color(0xFF131313),
                          onTap: (_phase == _CardPhase.listening ||
                                  _phase == _CardPhase.stopped)
                              ? _confirm
                              : null,
                          semantic: tr('Use this text'),
                        ),
                      ],
                    ),
                    if (_permission)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Column(
                          children: [
                            Text(
                              tr('Allow the microphone, then tap retry.'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: fg.withValues(alpha: 0.6),
                                fontSize: 12.5,
                              ),
                            ),
                            TextButton(
                              onPressed: () =>
                                  VoiceEngine.instance.openAppSettings(),
                              child: Text(tr('Open settings')),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  const _PulsingDot({required this.active});
  final bool active;

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _c.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_PulsingDot old) {
    super.didUpdateWidget(old);
    if (widget.active && !_c.isAnimating) {
      _c.repeat(reverse: true);
    } else if (!widget.active && _c.isAnimating) {
      _c.stop();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = widget.active ? _c.value : 0.0;
        return Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0xFFFF453A)
                .withValues(alpha: widget.active ? 0.55 + 0.45 * t : 0.35),
            boxShadow: widget.active
                ? [
                    BoxShadow(
                      color: const Color(0xFFFF453A)
                          .withValues(alpha: 0.35 * t),
                      blurRadius: 8,
                      spreadRadius: 2,
                    ),
                  ]
                : null,
          ),
        );
      },
    );
  }
}

/// Thin centre bars reacting to voice level, spring-smoothed.
/// Lightweight: one CustomPaint, no blur, 50 ms level samples.
class _Waveform extends StatefulWidget {
  const _Waveform({required this.active, required this.color});
  final bool active;
  final Color color;

  @override
  State<_Waveform> createState() => _WaveformState();
}

class _WaveformState extends State<_Waveform>
    with SingleTickerProviderStateMixin {
  static const _bars = 27;
  final List<double> _history = List.filled(_bars, 0);
  final List<double> _shown = List.filled(_bars, 0);
  Timer? _sample;
  late final AnimationController _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 90),
    )..addListener(_smooth);
    if (widget.active) _startSampling();
  }

  void _startSampling() {
    _sample?.cancel();
    _sample = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (!mounted || !widget.active) return;
      _history.removeAt(0);
      _history.add(VoiceEngine.instance.level.value);
      if (!_ticker.isAnimating) _ticker.forward(from: 0);
    });
  }

  @override
  void didUpdateWidget(_Waveform old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _startSampling();
    } else if (!widget.active && old.active) {
      // Settle to a static waveform; no perpetual timers in
      // idle voice-message bubbles.
      _sample?.cancel();
      _sample = null;
      for (var i = 0; i < _bars; i++) {
        _history[i] = 0;
      }
      if (!_ticker.isAnimating) _ticker.forward(from: 0);
    }
  }

  void _smooth() {
    var moved = false;
    for (var i = 0; i < _bars; i++) {
      final target = _history[i];
      final next = _shown[i] + (target - _shown[i]) * 0.45;
      if ((next - _shown[i]).abs() > 0.001) moved = true;
      _shown[i] = next;
    }
    if (mounted) setState(() {});
    if (moved && mounted) {
      // Keep easing toward the target between samples.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_ticker.isAnimating) _ticker.forward(from: 0);
      });
    }
  }

  @override
  void dispose() {
    _sample?.cancel();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 34,
      child: CustomPaint(
        painter: _WaveformPainter(List.of(_shown), widget.color),
        size: Size.infinite,
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter(this.levels, this.color);
  final List<double> levels;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final n = levels.length;
    final gap = size.width / n;
    final barWidth = math.min(3.0, gap * 0.45);
    final paint = Paint()
      ..color = color.withValues(alpha: 0.9)
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < n; i++) {
      // Centre envelope: middle bars taller, edges calmer.
      final envelope = 0.45 + 0.55 * math.sin(math.pi * (i + 0.5) / n);
      final level = levels[i].clamp(0.0, 1.0);
      final h = 3 + (size.height - 6) * envelope * (0.12 + 0.88 * level);
      final x = gap * (i + 0.5);
      final y = (size.height - h) / 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x - barWidth / 2, y, barWidth, h),
          Radius.circular(barWidth / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_WaveformPainter old) =>
      old.color != color || old.levels != levels;
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.fg,
    required this.filled,
    required this.onTap,
    required this.semantic,
    this.fillColor,
  });

  final IconData icon;
  final Color fg;
  final bool filled;
  final Color? fillColor;
  final VoidCallback? onTap;
  final String semantic;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Semantics(
      button: true,
      label: semantic,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 180),
          opacity: enabled ? 1 : 0.35,
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: filled
                  ? (fillColor ?? Colors.white)
                  : fg.withValues(alpha: 0.10),
              border: filled
                  ? null
                  : Border.all(color: fg.withValues(alpha: 0.14)),
              boxShadow: filled
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22),
                        blurRadius: 14,
                        offset: const Offset(0, 5),
                      ),
                    ]
                  : null,
            ),
            child: Icon(icon, size: 21, color: fg),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Language picker + one-time pack download sheet
// ---------------------------------------------------------------------------

/// Returns the chosen language once its pack is ready, or null when
/// the user backs out. First use downloads the pack (~29-37 MB) with
/// progress; after that voice input works offline.
Future<VoiceLanguage?> showVoiceLanguageSheet(BuildContext context) {
  return showModalBottomSheet<VoiceLanguage>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (context) => const _VoiceLanguageSheet(),
  );
}

class _VoiceLanguageSheet extends StatefulWidget {
  const _VoiceLanguageSheet();

  @override
  State<_VoiceLanguageSheet> createState() => _VoiceLanguageSheetState();
}

class _VoiceLanguageSheetState extends State<_VoiceLanguageSheet> {
  final _ready = <String, bool>{};
  String? _selected;
  String? _downloading;
  double _progress = 0;
  String _progressLabel = '';
  String _error = '';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final store = VoicePackStore.instance;
    // First time: pre-highlight the app language (bn/ja/en).
    _selected = await store.selectedCode() ??
        (voiceLanguageByCode(language.value)?.code);
    for (final lang in voiceLanguages) {
      _ready[lang.code] = await store.isReady(lang);
    }
    if (mounted) setState(() {});
  }

  Future<void> _pick(VoiceLanguage lang) async {
    if (_downloading != null) return;
    final store = VoicePackStore.instance;
    await store.select(lang.code);
    if (await store.isReady(lang)) {
      if (mounted) Navigator.of(context).pop(lang);
      return;
    }
    setState(() {
      _downloading = lang.code;
      _progress = 0;
      _progressLabel = lang.nativeName;
      _error = '';
      _selected = lang.code;
    });
    try {
      await store.download(lang, onProgress: (p, label) {
        if (!mounted) return;
        setState(() {
          _progress = p;
          _progressLabel = label;
        });
      });
      _ready[lang.code] = true;
      if (mounted) Navigator.of(context).pop(lang);
    } on VoiceException catch (e) {
      if (mounted) {
        setState(() {
          _downloading = null;
          _error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _downloading = null;
          _error = tr('Download failed.');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(12, 0, 12, 12 + bottom),
      child: LiquidGlass(
        radius: 28,
        blur: 18,
        child: Container(
          decoration: BoxDecoration(
            color: dark ? const Color(0xF21A1A1A) : const Color(0xF7FFFFFF),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(
              color: dark
                  ? Colors.white.withValues(alpha: 0.14)
                  : Colors.black.withValues(alpha: 0.08),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4.5,
                  decoration: BoxDecoration(
                    color: fg.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  VoiceMicIcon(size: 22, color: fg),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Which language will you speak?'),
                      style: TextStyle(
                        color: fg,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                tr('Downloads once, then voice works offline. '
                    'Your voice stays on this phone.'),
                style: TextStyle(
                  color: fg.withValues(alpha: 0.62),
                  fontSize: 13.5,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 14),
              for (final lang in voiceLanguages)
                _LanguageRow(
                  lang: lang,
                  fg: fg,
                  ready: _ready[lang.code] ?? false,
                  selected: _selected == lang.code,
                  downloading: _downloading == lang.code,
                  progress: _progress,
                  progressLabel: _progressLabel,
                  onTap: () => _pick(lang),
                ),
              if (_error.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  _error,
                  style: const TextStyle(
                      color: Color(0xFFFF6B61), fontSize: 13.5),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                tr('Wi-Fi recommended for the first download.'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: fg.withValues(alpha: 0.5),
                  fontSize: 12.5,
                ),
              ),
              const SizedBox(height: 6),
              const VoiceLicenceNote(),
            ],
          ),
        ),
      ),
    );
  }
}

class _LanguageRow extends StatelessWidget {
  const _LanguageRow({
    required this.lang,
    required this.fg,
    required this.ready,
    required this.selected,
    required this.downloading,
    required this.progress,
    required this.progressLabel,
    required this.onTap,
  });

  final VoiceLanguage lang;
  final Color fg;
  final bool ready;
  final bool selected;
  final bool downloading;
  final double progress;
  final String progressLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        decoration: BoxDecoration(
          color: fg.withValues(alpha: selected ? 0.12 : 0.05),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: fg.withValues(alpha: selected ? 0.28 : 0.08),
          ),
        ),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        lang.nativeName,
                        style: TextStyle(
                          color: fg,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        ready
                            ? '${lang.name} · ${tr('Ready, works offline')}'
                            : '${lang.name} · ${lang.packMb + _vadMb} MB',
                        style: TextStyle(
                          color: fg.withValues(alpha: 0.55),
                          fontSize: 12.5,
                        ),
                      ),
                    ],
                  ),
                ),
                if (downloading)
                  Text(
                    '${(progress * 100).round()}%',
                    style: TextStyle(
                      color: fg,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  )
                else if (ready)
                  Icon(Icons.check_circle_rounded, color: fg, size: 22)
                else
                  Icon(Icons.download_rounded,
                      color: fg.withValues(alpha: 0.7), size: 22),
              ],
            ),
            if (downloading) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: progress <= 0 ? null : progress,
                  minHeight: 5,
                  backgroundColor: fg.withValues(alpha: 0.12),
                  valueColor: AlwaysStoppedAnimation<Color>(fg),
                ),
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '${tr('Downloading')} $progressLabel…',
                  style: TextStyle(
                    color: fg.withValues(alpha: 0.6),
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Apache 2.0 / MIT attribution, shown in the pack sheet + Settings.
class VoiceLicenceNote extends StatelessWidget {
  const VoiceLicenceNote({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    return Text(
      'Voice recognition: TinyASR by Telegram (Apache License 2.0). '
      'Voice activity detection: Silero VAD (MIT License, '
      'Copyright (c) 2020-present Silero Team). '
      'Models trained primarily on YODAS v3 (CC BY 3.0).',
      textAlign: TextAlign.center,
      style: TextStyle(
        color: fg.withValues(alpha: 0.42),
        fontSize: 10.5,
        height: 1.35,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Settings: voice packs section
// ---------------------------------------------------------------------------

/// Settings section: speaking language, downloaded packs with size +
/// delete, licence note. Inserted into settings.dart as one block.
class VoicePacksSettings extends StatefulWidget {
  const VoicePacksSettings({super.key});

  @override
  State<VoicePacksSettings> createState() => _VoicePacksSettingsState();
}

class _VoicePacksSettingsState extends State<VoicePacksSettings> {
  final _ready = <String, bool>{};
  final _bytes = <String, int>{};
  String? _selected;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final store = VoicePackStore.instance;
    _selected = await store.selectedCode();
    for (final lang in voiceLanguages) {
      _ready[lang.code] = await store.isReady(lang);
      _bytes[lang.code] = await store.packBytes(lang);
    }
    if (mounted) setState(() {});
  }

  Future<void> _changeLanguage() async {
    final lang = await showVoiceLanguageSheet(context);
    if (lang != null) await _refresh();
  }

  Future<void> _delete(VoiceLanguage lang) async {
    await VoicePackStore.instance.deletePack(lang);
    await VoiceEngine.instance.unload();
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    final selected = voiceLanguageByCode(_selected);
    final downloaded = voiceLanguages
        .where((l) => (_ready[l.code] ?? false))
        .toList();
    // One row per pack file (hi/ur/mr share a file).
    final seenPacks = <String>{};
    downloaded.retainWhere((l) => seenPacks.add(l.packFile));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            VoiceMicIcon(size: 20, color: fg),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('Voice input'),
                style: TextStyle(
                  color: fg,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          tr('Speak instead of typing in chats and search. '
              'Works offline after a one-time language download.'),
          style: TextStyle(
            color: fg.withValues(alpha: 0.6),
            fontSize: 13,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 12),
        GestureDetector(
          onTap: _changeLanguage,
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: fg.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: fg.withValues(alpha: 0.1)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    selected == null
                        ? tr('Choose speaking language')
                        : '${tr('Speaking language')}: ${selected.nativeName}',
                    style: TextStyle(
                      color: fg,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Icon(Icons.chevron_right_rounded,
                    color: fg.withValues(alpha: 0.6)),
              ],
            ),
          ),
        ),
        for (final lang in downloaded) ...[
          const SizedBox(height: 8),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: fg.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: fg.withValues(alpha: 0.08)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${voiceLanguages.where((l) => l.packFile == lang.packFile).map((l) => l.nativeName).join(' / ')} · '
                    '${((_bytes[lang.code] ?? 0) / (1024 * 1024)).toStringAsFixed(0)} MB',
                    style: TextStyle(color: fg, fontSize: 14.5),
                  ),
                ),
                GestureDetector(
                  onTap: () => _delete(lang),
                  behavior: HitTestBehavior.opaque,
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(Icons.delete_outline_rounded,
                        color: fg.withValues(alpha: 0.7), size: 21),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        const VoiceLicenceNote(),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Community voice-note transcript (tap to transcribe, cached)
// ---------------------------------------------------------------------------

/// "Show text" pill under a voice message. Transcribes on this phone
/// only when tapped (never auto for every message), caches the text,
/// keeps the original voice message untouched.
class VoiceTranscriptButton extends StatefulWidget {
  const VoiceTranscriptButton({
    super.key,
    required this.audioUrl,
    required this.cacheId,
    this.contextHint,
  });

  final String audioUrl;

  /// Stable message id for the transcript cache.
  final String cacheId;
  final String? contextHint;

  @override
  State<VoiceTranscriptButton> createState() =>
      _VoiceTranscriptButtonState();
}

class _VoiceTranscriptButtonState extends State<VoiceTranscriptButton> {
  String? _text;
  bool _busy = false;
  bool _expanded = false;
  String _error = '';

  String get _cacheKey {
    // FNV-1a 64-bit: stable across runs (String.hashCode is
    // not), keyed by message id + audio URL.
    var hash = 0xcbf29ce484222325;
    for (final unit in '${widget.cacheId}|${widget.audioUrl}'.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xffffffffffffffff;
    }
    return 'voiceTx_${hash.toUnsigned(64).toRadixString(16)}';
  }

  @override
  void initState() {
    super.initState();
    getPref(_cacheKey).then((v) {
      if (mounted && v != null && v.isNotEmpty) {
        setState(() => _text = v);
      }
    });
  }

  Future<void> _tap() async {
    if (_busy) return;
    if (_text != null) {
      setState(() => _expanded = !_expanded);
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    File? temp;
    try {
      if (!await VoiceEngine.instance.available()) {
        throw VoiceException(
            tr('Voice input is not available on this device.'));
      }
      final store = VoicePackStore.instance;
      var lang = voiceLanguageByCode(await store.selectedCode());
      if (lang == null || !await store.isReady(lang)) {
        if (!mounted) return;
        lang = await showVoiceLanguageSheet(context);
        if (lang == null) return;
      }
      temp = await _downloadAudio(widget.audioUrl);
      final text = await VoiceEngine.instance.transcribeFile(
        temp.path,
        lang,
        contextHint: widget.contextHint,
      );
      if (text.isEmpty) {
        throw VoiceException(tr('No speech was found in this message.'));
      }
      await setPref(_cacheKey, text);
      if (mounted) {
        setState(() {
          _text = text;
          _expanded = true;
        });
      }
    } on VoiceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) {
        setState(() => _error = tr('Could not transcribe this message.'));
      }
    } finally {
      try {
        await temp?.delete();
      } catch (_) {}
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<File> _downloadAudio(String url) async {
    final dir = await VoicePackStore.instance.dir();
    final file = File(
        '${dir.path}/note_${DateTime.now().microsecondsSinceEpoch}.audio');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw VoiceException(tr('Voice message could not be downloaded.'));
      }
      final sink = file.openWrite();
      var bytes = 0;
      try {
        await for (final chunk
            in response.timeout(const Duration(seconds: 30))) {
          bytes += chunk.length;
          if (bytes > 64 * 1024 * 1024) {
            throw VoiceException(tr('This voice message is too large.'));
          }
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      return file;
    } catch (_) {
      try {
        await file.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        GestureDetector(
          onTap: _tap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: fg.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(99),
              border: Border.all(color: fg.withValues(alpha: 0.12)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_busy)
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(fg),
                    ),
                  )
                else
                  Icon(
                    _text == null
                        ? Icons.subtitles_outlined
                        : (_expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded),
                    size: 16,
                    color: fg,
                  ),
                const SizedBox(width: 6),
                Text(
                  _busy
                      ? tr('Transcribing…')
                      : (_text == null
                          ? tr('Show text')
                          : tr('Voice text')),
                  style: TextStyle(
                    color: fg,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topLeft,
          child: (_expanded && _text != null)
              ? Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: SelectableText(
                    _text!,
                    style: TextStyle(
                      color: fg.withValues(alpha: 0.92),
                      fontSize: 14.5,
                      height: 1.4,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _error,
              style:
                  const TextStyle(color: Color(0xFFFF6B61), fontSize: 12.5),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Community voice note: recorder sheet + player bubble
// ---------------------------------------------------------------------------

/// Record a voice message. Returns the local .m4a path + seconds,
/// or null when cancelled. Upload/send is community.dart's job.
Future<({String path, int seconds})?> showVoiceNoteRecorder(
    BuildContext context) {
  return showModalBottomSheet<({String path, int seconds})>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    isDismissible: false,
    enableDrag: false,
    builder: (context) => const _VoiceNoteRecorder(),
  );
}

class _VoiceNoteRecorder extends StatefulWidget {
  const _VoiceNoteRecorder();

  @override
  State<_VoiceNoteRecorder> createState() => _VoiceNoteRecorderState();
}

class _VoiceNoteRecorderState extends State<_VoiceNoteRecorder> {
  Timer? _timer;
  Timer? _levelTimer;
  int _seconds = 0;
  bool _recording = false;
  bool _busy = false;
  bool _closed = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _begin();
  }

  @override
  void dispose() {
    _closed = true;
    _timer?.cancel();
    _levelTimer?.cancel();
    if (_recording) VoiceEngine.instance.recordNoteCancel();
    super.dispose();
  }

  Future<void> _begin() async {
    try {
      await VoiceEngine.instance.recordNoteStart();
      if (_closed || !mounted) {
        await VoiceEngine.instance.recordNoteCancel();
        return;
      }
      setState(() => _recording = true);
      _levelTimer = Timer.periodic(const Duration(milliseconds: 60),
          (_) async {
        VoiceEngine.instance.level.value =
            await VoiceEngine.instance.noteLevel();
      });
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => _seconds++);
        if (_seconds >= 175) _send();
      });
    } on VoicePermissionException {
      if (mounted) {
        setState(() => _error =
            tr('Microphone permission is needed for voice input.'));
      }
    } on VoiceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) {
        setState(() => _error = tr('Voice input could not start.'));
      }
    }
  }

  Future<void> _send() async {
    if (_busy || _closed || !_recording) return;
    _closed = true;
    _busy = true;
    _timer?.cancel();
    try {
      final note = await VoiceEngine.instance.recordNoteStop();
      _recording = false;
      if (mounted) {
        Navigator.of(context)
            .pop((path: note.path, seconds: note.seconds));
      }
    } on VoiceException catch (e) {
      // Too short: sheet stays open so the user can retry/cancel.
      _closed = false;
      if (mounted) {
        setState(() {
          _error = e.message;
          _recording = false;
          _busy = false;
        });
      }
    }
  }

  Future<void> _cancel() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    if (_recording) await VoiceEngine.instance.recordNoteCancel();
    _recording = false;
    if (mounted) Navigator.of(context).pop();
  }

  String get _clock =>
      '${_seconds ~/ 60}:${(_seconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? Colors.white : const Color(0xFF131313);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: LiquidGlass(
        radius: 28,
        blur: 18,
        child: Container(
          decoration: BoxDecoration(
            color: dark ? const Color(0xF21A1A1A) : const Color(0xF7FFFFFF),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(
              color: dark
                  ? Colors.white.withValues(alpha: 0.14)
                  : Colors.black.withValues(alpha: 0.08),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  _PulsingDot(active: _recording),
                  const SizedBox(width: 8),
                  Text(
                    _error.isEmpty
                        ? '${tr('Recording voice message')} · $_clock'
                        : tr('Voice message'),
                    style: TextStyle(
                      color: fg,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              if (_error.isNotEmpty)
                Text(
                  _error,
                  style: const TextStyle(
                      color: Color(0xFFFF6B61), fontSize: 14),
                )
              else
                _Waveform(active: _recording, color: fg),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _RoundButton(
                    icon: Icons.close_rounded,
                    fg: fg,
                    filled: false,
                    onTap: _cancel,
                    semantic: tr('Cancel'),
                  ),
                  _RoundButton(
                    icon: Icons.send_rounded,
                    fg: dark ? Colors.black : Colors.white,
                    filled: true,
                    fillColor:
                        dark ? Colors.white : const Color(0xFF131313),
                    onTap: _recording ? _send : null,
                    semantic: tr('Send voice message'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Voice-message bubble content: play/pause + tap-to-transcribe.
class VoiceNotePlayer extends StatelessWidget {
  const VoiceNotePlayer({
    super.key,
    required this.audioUrl,
    required this.cacheId,
    required this.color,
  });

  final String audioUrl;
  final String cacheId;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final engine = VoiceEngine.instance;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<String?>(
          valueListenable: engine.playingNoteUrl,
          builder: (context, playing, _) {
            final isPlaying = playing == audioUrl;
            return GestureDetector(
              onTap: () async {
                try {
                  if (isPlaying) {
                    await engine.stopNote();
                  } else {
                    await engine.playNote(audioUrl);
                  }
                } on VoiceException catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(e.message),
                        behavior: SnackBarBehavior.floating,
                      ),
                    );
                  }
                }
              },
              behavior: HitTestBehavior.opaque,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: color.withValues(alpha: 0.14),
                      border:
                          Border.all(color: color.withValues(alpha: 0.2)),
                    ),
                    child: Icon(
                      isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      color: color,
                      size: 23,
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 110,
                    child: _Waveform(active: isPlaying, color: color),
                  ),
                ],
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        VoiceTranscriptButton(audioUrl: audioUrl, cacheId: cacheId),
      ],
    );
  }
}
