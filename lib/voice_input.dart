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

import 'bridge.dart'
    show getPref, layerBackArmed, layerBackHandler, setPref;
import 'i18n.dart' show language, tr;
import 'theme.dart' show LiquidGlass, OnairGlass, gfxOf;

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
/// Thrown inside [VoicePackStore] when the caller cancelled a
/// download (sheet dismissed). The partial .gz.part file is kept
/// so a later attempt resumes; nothing is renamed into place and
/// no language is selected.
class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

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
    bool Function()? isCancelled,
  }) {
    if (isCancelled?.call() ?? false) {
      return Future.error(const _DownloadCancelled());
    }
    // Serialize per pack: dismissing and reopening the sheet must
    // never run two writers on the same .part file.
    // One global lock: every download also fetches the shared
    // VAD file, so per-pack locking is not enough.
    final running = _inFlight['all'];
    if (running != null) {
      // Run after the current download whether it succeeded,
      // failed or was cancelled; re-check cancellation then, so
      // a sheet dismissed while queued never starts a download.
      return running.then(
        (_) => download(lang,
            onProgress: onProgress, isCancelled: isCancelled),
        onError: (_) => download(lang,
            onProgress: onProgress, isCancelled: isCancelled),
      );
    }
    final future =
        _download(lang, onProgress: onProgress, isCancelled: isCancelled);
    _inFlight['all'] = future;
    return future.whenComplete(() => _inFlight.remove('all'));
  }

  void _throwIfCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) {
      throw const _DownloadCancelled();
    }
  }

  Future<void> _download(
    VoiceLanguage lang, {
    required void Function(double progress, String label) onProgress,
    bool Function()? isCancelled,
  }) async {
    _throwIfCancelled(isCancelled);
    final vad = await vadFile();
    _throwIfCancelled(isCancelled);
    if (!await _ready(vad, 512 * 1024)) {
      await _downloadGz(
        '$_hfBase/$_vadFile.gz',
        vad,
        minBytes: 512 * 1024,
        onProgress: (p) => onProgress(p * 0.05, tr('Voice engine')),
        isCancelled: isCancelled,
      );
    }
    _throwIfCancelled(isCancelled);
    final pack = await packFile(lang);
    _throwIfCancelled(isCancelled);
    if (!await _ready(pack, 10 * 1024 * 1024)) {
      await _downloadGz(
        '$_hfBase/${lang.packFile}.gz',
        pack,
        minBytes: 10 * 1024 * 1024,
        onProgress: (p) =>
            onProgress(0.05 + p * 0.95, lang.nativeName),
        isCancelled: isCancelled,
      );
    }
    _throwIfCancelled(isCancelled);
    onProgress(1, lang.nativeName);
  }

  Future<void> _downloadGz(
    String url,
    File target, {
    required int minBytes,
    required void Function(double progress) onProgress,
    bool Function()? isCancelled,
  }) async {
    final part = File('${target.path}.gz.part');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    // Cancel must bite promptly even when the network stalls:
    // polling isCancelled per chunk left a hung getUrl/close()
    // (or a long gunzip) holding the global download lock until
    // the 30s stream timeout. A watcher force-closes the client
    // the moment cancellation lands, so every pending network
    // await errors at once and the lock frees; the gunzip below
    // races the same signal. The .part file is kept resumable
    // and is never renamed on this path.
    final cancelSignal = Completer<void>();
    Timer? cancelWatcher;
    if (isCancelled != null) {
      cancelWatcher =
          Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (isCancelled() && !cancelSignal.isCompleted) {
          cancelSignal.complete();
          client.close(force: true);
        }
      });
    }
    try {
      var existing = 0;
      try {
        if (await part.exists()) existing = await part.length();
      } catch (_) {}
      _throwIfCancelled(isCancelled);
      final request = await client.getUrl(Uri.parse(url));
      _throwIfCancelled(isCancelled);
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      var response = await request.close();
      _throwIfCancelled(isCancelled);
      if (response.statusCode == 416 && existing > 0) {
        // Part is already complete or stale: drop it and retry
        // fresh once instead of wedging on 416 forever.
        await response.drain<void>().catchError((_) {});
        _throwIfCancelled(isCancelled);
        try {
          await part.delete();
        } catch (_) {}
        existing = 0;
        final retry = await client.getUrl(Uri.parse(url));
        response = await retry.close();
        _throwIfCancelled(isCancelled);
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
          _throwIfCancelled(isCancelled);
          try {
            await part.delete();
          } catch (_) {}
          existing = 0;
          resumed = false;
          final retry = await client.getUrl(Uri.parse(url));
          response = await retry.close();
          _throwIfCancelled(isCancelled);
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
          // Real cancel: stop writing at once. The .part file
          // stays on disk, safely resumable by a later attempt.
          _throwIfCancelled(isCancelled);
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
      _throwIfCancelled(isCancelled);
      // Gunzip into a temp file, verify, then rename into place.
      // Raced against cancellation: a cancel mid-gunzip stops
      // the pipe at once (subscription cancelled, temp dropped,
      // .part kept resumable, never renamed) instead of holding
      // the global lock until the whole pack decompresses.
      final tmp = File('${target.path}.tmp');
      final out = tmp.openWrite();
      final gunzipDone = Completer<void>();
      final gunzipSub =
          part.openRead().transform(gzip.decoder).listen(
        out.add,
        onError: (Object e) {
          if (!gunzipDone.isCompleted) gunzipDone.completeError(e);
        },
        onDone: () {
          if (!gunzipDone.isCompleted) gunzipDone.complete();
        },
        cancelOnError: true,
      );
      Object? gunzipFailure;
      try {
        await Future.any<void>([
          gunzipDone.future,
          cancelSignal.future.then<void>(
              (_) => throw const _DownloadCancelled()),
        ]);
      } catch (e) {
        gunzipFailure = e;
      } finally {
        await gunzipSub.cancel();
        await out.close();
      }
      if (gunzipFailure is _DownloadCancelled ||
          (isCancelled?.call() ?? false)) {
        // Cancelled while gunzipping: drop the temp file, keep
        // the .part for resume, never rename into place.
        try {
          await tmp.delete();
        } catch (_) {}
        throw const _DownloadCancelled();
      }
      if (gunzipFailure != null) {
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
      _throwIfCancelled(isCancelled);
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
      try {
        await part.delete();
      } catch (_) {}
    } on _DownloadCancelled {
      rethrow;
    } on VoiceException {
      rethrow;
    } catch (_) {
      // The cancel watcher force-closing the client surfaces
      // here as a socket error: that is a cancellation, not a
      // download failure.
      if (isCancelled?.call() ?? false) {
        throw const _DownloadCancelled();
      }
      throw VoiceException(
          '${tr('Download failed.')} '
          '${tr('Check your connection and try again.')}');
    } finally {
      cancelWatcher?.cancel();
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

  /// Monotonic claim of the dictation session that owns the
  /// engine. Every [start] claims the next value synchronously
  /// on entry, so a stale card whose start returns after a newer
  /// session claimed the engine can prove it no longer owns the
  /// mic and must not cancel the newer session. [cancel] does
  /// not bump the claim: a start that lands after its own card
  /// cancelled still owns the engine, so its stale completion
  /// can cancel the orphan mic it just started.
  int _sessionClaim = 0;

  /// The latest [start] claim. Read synchronously right after
  /// calling [start] (the claim happens before its first await)
  /// to learn that attempt's token while it is still pending.
  int get sessionClaim => _sessionClaim;

  bool ownsSession(int claim) => claim == _sessionClaim;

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
      // Bounded: first load takes seconds, but a hung native
      // prepare must surface as an error (retry/cancel live,
      // busy flags reset), never a card stuck in Preparing.
      await _channel.invokeMethod<bool>('prepare', {
        'packPath': pack.path,
        'vadPath': vad.path,
      }).timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw VoiceException(tr('Voice pack took too long to load.'));
    } on PlatformException catch (e) {
      throw VoiceException(e.message ?? tr('Voice pack could not load.'));
    }
  }

  /// Start listening. Throws [VoiceException] with code PERMISSION
  /// in [VoiceException.message] prefix when mic permission is
  /// missing (the native side has already shown the system prompt).
  /// Returns this attempt's session claim (see [sessionClaim]):
  /// the caller passes it to [cancelSession] so a stale card can
  /// never cancel a newer session's microphone.
  Future<int> start(VoiceLanguage lang, {String? contextHint}) async {
    final claim = ++_sessionClaim;
    _ensureEventListener();
    final store = VoicePackStore.instance;
    final pack = await store.packFile(lang);
    final vad = await store.vadFile();
    // A newer session claimed the engine while paths resolved:
    // never reset its transcript/waiter or start native again.
    if (!ownsSession(claim)) return claim;
    _committed = '';
    _partial = '';
    _publish();
    level.value = 0;
    _finalWaiter = Completer<VoiceTranscript>();
    var timedOut = false;
    final native = _channel.invokeMethod<bool>('start', {
      'lang': lang.code,
      'context': contextHint,
      'packPath': pack.path,
      'vadPath': vad.path,
    });
    // A timeout abandons the native call, it does not stop it:
    // if it lands afterwards the mic may start with no UI left.
    // Cancel then, but only while this attempt is still the
    // latest claim — a newer session owns the mic by then and
    // must stay untouched.
    unawaited(native.then((_) {
      if (timedOut) unawaited(cancelSession(claim));
    }, onError: (_) {}));
    try {
      // Bounded like prepare: a hung native start must surface
      // as an error (retry/cancel live), never a card stuck in
      // Preparing. Generous, so a permission prompt the native
      // side is waiting on is not cut off early.
      await native.timeout(const Duration(seconds: 30));
      if (ownsSession(claim)) listening.value = true;
      return claim;
    } on TimeoutException {
      timedOut = true;
      // Cancel now if still ours; the late-completion handler
      // above cancels again if the mic lands after this.
      if (ownsSession(claim)) unawaited(cancel());
      throw VoiceException(tr('Voice input could not start.'));
    } on PlatformException catch (e) {
      // A stale failure must not clear the newer session's
      // final-transcript waiter.
      if (ownsSession(claim)) _finalWaiter = null;
      if (e.code == 'PERMISSION') {
        throw const VoicePermissionException();
      }
      throw VoiceException(e.message ?? tr('Voice input could not start.'));
    }
  }

  /// Stop and return the final transcript.
  Future<VoiceTranscript> stop() async {
    level.value = 0;
    final waiter = _finalWaiter;
    try {
      // Bounded: a hung native call must not stall confirm/stop
      // (and the final-transcript wait below) forever.
      await _channel
          .invokeMethod<bool>('stop')
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
    if (waiter == null) return transcript.value;
    return waiter.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => transcript.value,
    );
  }

  Future<void> cancel() async {
    level.value = 0;
    final waiter = _finalWaiter;
    _finalWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(const VoiceTranscript('', ''));
    }
    listening.value = false;
    try {
      await _channel
          .invokeMethod<bool>('cancel')
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
    _committed = '';
    _partial = '';
    _publish();
  }

  /// Cancel only if [claim] is still the latest [start] claim.
  /// A stale card (closed, superseded, or its start timed out)
  /// calling this after a newer session claimed the engine is a
  /// no-op, so it can never cancel the newer session's mic.
  Future<void> cancelSession(int claim) async {
    if (!ownsSession(claim)) return;
    await cancel();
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
      // Bounded: a long note may take a while on device, but a
      // hung native transcribe must end in an honest error with
      // the busy spinner reset, not spin forever.
      final text = await _channel.invokeMethod<String>('transcribeFile', {
        'path': path,
        'packPath': pack.path,
        'vadPath': vad.path,
        'lang': lang.code,
        'context': contextHint,
      }).timeout(const Duration(seconds: 120));
      return (text ?? '').trim();
    } on TimeoutException {
      throw VoiceException(tr('Transcribing took too long.'));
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
    level.value = 0;
    try {
      // Bounded: a hung native stop must surface as an error
      // the recorder sheet can recover from, never a trap.
      final r = await _channel
          .invokeMapMethod<String, dynamic>('recordNoteStop')
          .timeout(const Duration(seconds: 10));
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
    level.value = 0;
    try {
      // Bounded like cancel(): callers that await this (recorder
      // closing while starting) must always proceed, and the
      // fire-and-forget cancel paths must not pile up hung calls.
      await _channel
          .invokeMethod<bool>('recordNoteCancel')
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  Future<void> playNote(String url) async {
    _ensureEventListener();
    try {
      // Bounded: this returns when playback starts; a hung
      // native start must error honestly and reset the player's
      // busy flag instead of leaving a dead play button.
      await _channel
          .invokeMethod<bool>('playNote', {'url': url})
          .timeout(const Duration(seconds: 10));
    } on TimeoutException {
      throw VoiceException(tr('Voice message could not play.'));
    } on PlatformException catch (e) {
      throw VoiceException(
          e.message ?? tr('Voice message could not play.'));
    }
  }

  Future<void> stopNote() async {
    try {
      await _channel
          .invokeMethod<bool>('stopNote')
          .timeout(const Duration(seconds: 3));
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
    // Default ink is pure white / #131313, never onSurface:
    // that token is warm beige in the mono theme.
    final c = color ??
        (Theme.of(context).brightness == Brightness.dark
            ? Colors.white
            : const Color(0xFF131313));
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

/// Close the currently open voice listening card, cancelling the
/// microphone. Returns true if a card was open (and is now fully
/// closed, its [VoiceMicButton.onCardOpenChanged] having fired
/// false), false if no card was open. The language sheet that may
/// precede a card is not a card and is left alone.
bool closeActiveVoiceCard() {
  final owner = _VoiceMicButtonState._activeOwner;
  if (owner == null || owner._overlay == null) return false;
  owner._closeOverlay(cancel: true);
  return true;
}

/// Drop-in mic for any chat input or search bar.
///
/// Chat: confirmed text lands in [controller] editable, never sent.
/// Search: confirmed text lands in [controller], then [onSearch]
/// runs (the same path typed search uses). [contextHint] biases
/// recognition toward expected words (actress names, codes, titles).
///
/// [onCardOpenChanged] fires true when the listening card opens
/// and false once it is fully closed, by any path (cancel,
/// confirm, system Back, [closeActiveVoiceCard], or this button
/// leaving the screen). It does not fire for the language sheet
/// that may precede the card.
///
/// [onSheetOpenChanged] fires true when the speaking-language
/// sheet opens and false once it has fully closed, for both
/// sheets this button can raise: the first-use sheet before the
/// card and the in-card language-pill sheet over the card. It
/// never fires for the card itself. Callers covering the page
/// ambient while a voice surface is up use it for the sheet's
/// cover depth, paired with [onCardOpenChanged] for the card.
class VoiceMicButton extends StatefulWidget {
  const VoiceMicButton({
    super.key,
    required this.controller,
    this.mode = VoiceMode.chat,
    this.contextHint,
    this.onSearch,
    this.onCardOpenChanged,
    this.onSheetOpenChanged,
    this.size = 36,
    this.iconSize = 20,
  });

  final TextEditingController controller;
  final VoiceMode mode;
  final String? contextHint;
  final void Function(String text)? onSearch;
  final ValueChanged<bool>? onCardOpenChanged;
  final ValueChanged<bool>? onSheetOpenChanged;
  final double size;
  final double iconSize;

  @override
  State<VoiceMicButton> createState() => _VoiceMicButtonState();
}

class _VoiceMicButtonState extends State<VoiceMicButton> {
  static int _alive = 0;
  static Timer? _unloadTimer;
  static bool _cardOpen = false;

  /// The button whose card is currently open, for
  /// [closeActiveVoiceCard]. Set on show, cleared on every
  /// close path before the false notification fires.
  static _VoiceMicButtonState? _activeOwner;

  OverlayEntry? _overlay;
  bool _busy = false;

  /// Callback captured when the card opened, so the closing
  /// false always pairs with the opening true even if the
  /// widget is rebuilt with a different callback meanwhile.
  ValueChanged<bool>? _openChangedCallback;
  bool _openNotified = false;

  /// Same pairing for the language sheet: callback captured
  /// when the sheet opens, false always pairs with its true.
  ValueChanged<bool>? _sheetCallback;
  bool _sheetNotified = false;

  /// Engine session claim of the open card, reported by the
  /// card at every start attempt, so closing this button's card
  /// cancels only its own session — never a newer session's mic
  /// if this card was superseded meanwhile. Null while the card
  /// is still preparing (it has not started the mic yet).
  int? _cardSession;

  void _notifySheetOpen(bool open) {
    if (open == _sheetNotified) return;
    _sheetNotified = open;
    final callback = _sheetCallback;
    if (!open) _sheetCallback = null;
    try {
      callback?.call(open);
    } catch (_) {}
  }

  /// First-use language sheet, with the button's
  /// onSheetOpenChanged fired around it. The false fires in
  /// the finally, so dismiss, pick and error all pair up.
  Future<VoiceLanguage?> _showLanguageSheet() async {
    _sheetCallback = widget.onSheetOpenChanged;
    _notifySheetOpen(true);
    try {
      return await showVoiceLanguageSheet(context);
    } finally {
      _notifySheetOpen(false);
    }
  }

  void _notifyCardOpen(bool open) {
    if (open == _openNotified) return;
    _openNotified = open;
    final callback = _openChangedCallback;
    if (!open) _openChangedCallback = null;
    // A throwing listener must never trap the card or the mic.
    try {
      callback?.call(open);
    } catch (_) {}
  }

  // System Back while the card floats in an OverlayEntry: the
  // shell offers the press to layerBackHandler before walking
  // tab history (bridge.dart mechanism, same as Show search).
  // Registered when the card shows, previous handler/armed
  // state restored when it closes, so Back cancels the session
  // (mic off, card gone) instead of switching tabs under it.
  bool Function()? _prevLayerHandler;
  bool _prevLayerArmed = false;
  bool _layerRegistered = false;
  late final bool Function() _layerHandler = _handleLayerBack;

  bool _handleLayerBack() {
    if (_overlay == null) return false;
    _closeOverlay(cancel: true);
    return true;
  }

  void _registerLayerBack() {
    if (_layerRegistered) return;
    _prevLayerHandler = layerBackHandler;
    _prevLayerArmed = layerBackArmed.value;
    layerBackHandler = _layerHandler;
    layerBackArmed.value = true;
    _layerRegistered = true;
  }

  void _unregisterLayerBack() {
    if (!_layerRegistered) return;
    _layerRegistered = false;
    // Only restore if nobody replaced our handler meanwhile
    // (a page registering its own layer owns armed state then).
    if (layerBackHandler == _layerHandler) {
      layerBackHandler = _prevLayerHandler;
      layerBackArmed.value = _prevLayerArmed;
    }
    _prevLayerHandler = null;
  }

  @override
  void initState() {
    super.initState();
    _alive++;
    _unloadTimer?.cancel();
  }

  @override
  void dispose() {
    if (_busy && _overlay == null) _cardOpen = false;
    // Defer the false notification out of dispose: the listener
    // may setState on an ancestor that is mid-build removing
    // this button. The card itself is removed synchronously.
    _closeOverlay(cancel: true, deferNotify: true);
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

  void _closeOverlay({bool cancel = false, bool deferNotify = false}) {
    _unregisterLayerBack();
    // Only the button that opened the card cancels dictation;
    // disposing an unrelated mic must not kill another's session.
    final wasOpen = _overlay != null;
    if (wasOpen) {
      _cardOpen = false;
      if (cancel) {
        // Only this card's own session: a superseded card must
        // not cancel the newer session's mic. No claim yet
        // (still preparing) means this card never started the
        // mic, so there is nothing of its own to cancel.
        final claim = _cardSession;
        if (claim != null) {
          unawaited(VoiceEngine.instance.cancelSession(claim));
        }
      }
      _cardSession = null;
    }
    _overlay?.remove();
    _overlay = null;
    _busy = false;
    if (identical(_activeOwner, this)) _activeOwner = null;
    // Fully closed first (overlay gone, mic cancelling, flags
    // reset, active owner cleared), then fire false exactly
    // once. A listener may open a new card re-entrantly.
    if (wasOpen && _openNotified) {
      if (deferNotify) {
        scheduleMicrotask(() => _notifyCardOpen(false));
      } else {
        _notifyCardOpen(false);
      }
    }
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
      var persistOnStart = false;
      if (lang == null || !await store.isReady(lang)) {
        if (!mounted) return;
        lang = await _showLanguageSheet();
        // Sheet only returns a language. Backing out (null)
        // never changes the stored language, and a picked
        // language is persisted by the card only after its
        // prepare/start succeeds: a pack that fails to load
        // leaves the previously stored language in place.
        if (lang == null) return;
        persistOnStart = true;
      }
      if (!mounted) return;
      _showCard(lang, persistOnStart: persistOnStart);
    } catch (_) {
      _toast(tr('Voice input could not start.'));
    } finally {
      if (_overlay == null) {
        _busy = false;
        _cardOpen = false;
      }
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(_voiceSnackBar(context, message));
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

  void _showCard(VoiceLanguage lang, {bool persistOnStart = false}) {
    final overlay = Overlay.of(context);
    _cardSession = null;
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (context) => _VoiceCard(
        lang: lang,
        contextHint: widget.contextHint,
        persistOnStart: persistOnStart,
        onSheetOpenChanged: widget.onSheetOpenChanged,
        onEngineSession: (claim) => _cardSession = claim,
        onClose: () {
          // Same fully-closed cleanup + false notification as
          // every other path. The card already cancelled the
          // mic (or confirmed), so no second cancel here.
          if (identical(_overlay, entry)) {
            _closeOverlay();
          } else {
            entry.remove();
          }
        },
        onConfirm: (text) {
          if (identical(_overlay, entry)) {
            _closeOverlay();
          } else {
            entry.remove();
          }
          _insert(text);
        },
      ),
    );
    _overlay = entry;
    _activeOwner = this;
    _openChangedCallback = widget.onCardOpenChanged;
    _registerLayerBack();
    overlay.insert(entry);
    // State is fully open before firing true, so a listener
    // calling closeActiveVoiceCard() re-entrantly works.
    _notifyCardOpen(true);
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


// ---------------------------------------------------------------------------
// Voice theme: every voice surface follows the app accent.
// Violet/default -> purple glow + waveform + gradient buttons;
// mono (black-and-white) -> black/white only; any other accent ->
// that colour. Resolved once per build from the colour scheme.
// ---------------------------------------------------------------------------

class _VoiceTheme {
  const _VoiceTheme({
    required this.dark,
    required this.mono,
    required this.fg,
    required this.accent,
    required this.onAccent,
    required this.gradient,
  });

  final bool dark;
  final bool mono;
  final Color fg;

  /// Waveform / glow / tint colour. Mono: white in dark, black in
  /// light (never the ambient purple other glass keeps).
  final Color accent;

  /// Icon/label colour on the gradient button.
  final Color onAccent;

  /// Accent -> deeper shade (mono: white gradient in dark, black
  /// gradient in light).
  final List<Color> gradient;

  /// Frosted surface, opaque enough that text behind a sheet is
  /// blurred away, never readable through it.
  Color surface({required bool sheet}) => dark
      ? Color(sheet ? 0xFA161616 : 0xF2161616)
      : Color(sheet ? 0xFCFFFFFF : 0xF7FFFFFF);

  /// Recording dot + error text: always the theme hue (violet
  /// stays purple, any other accent keeps its colour, mono is
  /// fg black/white only — never a fixed red). Lightness is
  /// pulled into a readable band for the current brightness
  /// while the hue/saturation stay the accent's.
  Color get signal {
    if (mono) return fg;
    final hsl = HSLColor.fromColor(accent);
    final lightness = dark
        ? hsl.lightness.clamp(0.68, 0.85)
        : hsl.lightness.clamp(0.28, 0.45);
    return hsl
        .withLightness(lightness.toDouble())
        .withSaturation(
            (hsl.saturation + 0.08).clamp(0.0, 1.0).toDouble())
        .toColor();
  }
}

Color _deepen(Color c, double amount) {
  final hsl = HSLColor.fromColor(c);
  return hsl
      .withLightness((hsl.lightness - amount).clamp(0.08, 0.92))
      .withSaturation((hsl.saturation + 0.04).clamp(0.0, 1.0))
      .toColor();
}

_VoiceTheme _voiceTheme(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  final dark = scheme.brightness == Brightness.dark;
  final mono = OnairGlass.isMono(context);
  final fg = dark ? Colors.white : const Color(0xFF131313);
  final accent = mono ? fg : scheme.primary;
  final gradient = mono
      ? (dark
          ? const [Colors.white, Color(0xFFD9D9D9)]
          : const [Color(0xFF2A2A2A), Color(0xFF131313)])
      : [
          _deepen(accent, dark ? 0.10 : 0.02),
          _deepen(accent, dark ? 0.22 : 0.16),
        ];
  // White on the deepened accent (violet screenshot look); dark
  // ink only where the gradient itself stays pale (amber).
  final onAccent = gradient.last.computeLuminance() > 0.22
      ? const Color(0xFF131313)
      : Colors.white;
  return _VoiceTheme(
    dark: dark,
    mono: mono,
    fg: fg,
    accent: accent,
    onAccent: onAccent,
    gradient: gradient,
  );
}

/// Every voice SnackBar carries explicit theme colours: neutral
/// near-opaque surface, fg text, accent border. The default
/// SnackBar tokens (inverseSurface/onInverseSurface) are warm
/// beige in the mono theme and must never leak; mono here is
/// pure black/white/grey, colour themes keep their accent hue.
SnackBar _voiceSnackBar(BuildContext context, String message) {
  final theme = _voiceTheme(context);
  return SnackBar(
    content: Text(
      message,
      style: TextStyle(
        color: theme.fg,
        fontSize: 14.5,
        fontWeight: FontWeight.w600,
      ),
    ),
    backgroundColor: theme.surface(sheet: true),
    behavior: SnackBarBehavior.floating,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(
        color: theme.accent.withValues(alpha: theme.mono ? 0.35 : 0.45),
      ),
    ),
  );
}

/// Ambient theme glow blooming inside the card: a soft radial
/// bloom top-centre/right plus a fainter one bottom-left, slowly
/// pulsing/drifting. One gradient repaint, no blur of its own.
class _AmbientGlow extends StatefulWidget {
  const _AmbientGlow({required this.theme, this.active = true});
  final _VoiceTheme theme;

  /// Animate only while listening/preparing. Error, stopped,
  /// idle and covered surfaces keep a static glow: no perpetual
  /// repaint behind sheets or on dead-end cards.
  final bool active;

  @override
  State<_AmbientGlow> createState() => _AmbientGlowState();
}

class _AmbientGlowState extends State<_AmbientGlow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4600),
  )..addListener(_tick);

  // Quantized phase actually painted: 115 steps over the 4.6s
  // cycle = ~25fps, like the Community ambient. The drift is
  // slow; repainting gradients at 60-120fps was pure waste.
  double _q = 0;
  bool _lite = false;

  void _tick() {
    final q = (_c.value * 115).floorToDouble() / 115;
    if (q != _q && mounted) setState(() => _q = q);
  }

  bool get _shouldAnimate =>
      widget.active && !_lite && TickerMode.of(context);

  void _syncAnimation() {
    if (_shouldAnimate) {
      if (!_c.isAnimating) _c.repeat(reverse: true);
    } else if (_c.isAnimating) {
      _c.stop();
      _q = (_c.value * 115).floorToDouble() / 115;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(_AmbientGlow old) {
    super.didUpdateWidget(old);
    if (widget.active != old.active) _syncAnimation();
  }

  @override
  void dispose() {
    _c.removeListener(_tick);
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.theme;
    // Lite graphics: static glow, no ticker at all (same rule
    // as the Community ambient). gfxOf registers a dependency,
    // so a tier change rebuilds and re-syncs here.
    _lite = gfxOf(context) == 'lite';
    _syncAnimation();
    final mainAlpha = t.mono ? (t.dark ? 0.10 : 0.06) : (t.dark ? 0.34 : 0.20);
    final sideAlpha = t.mono ? 0.05 : (t.dark ? 0.13 : 0.09);
    return IgnorePointer(
      child: RepaintBoundary(
        child: Builder(
          builder: (context) {
            final v =
                Curves.easeInOut.transform(_lite ? 0.35 : _q);
            final strength = 0.82 + 0.18 * v;
            return Stack(
              children: [
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: Alignment(0.55 - 0.18 * v, -0.55),
                        radius: 1.15,
                        colors: [
                          t.accent.withValues(alpha: mainAlpha * strength),
                          t.accent.withValues(alpha: mainAlpha * 0.35 * strength),
                          t.accent.withValues(alpha: 0),
                        ],
                        stops: const [0, 0.45, 1],
                      ),
                    ),
                  ),
                ),
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: const Alignment(-0.85, 0.95),
                        radius: 0.95,
                        colors: [
                          t.accent.withValues(alpha: sideAlpha * strength),
                          t.accent.withValues(alpha: 0),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Shared glass shell for the voice card and every voice sheet:
/// LiquidGlass blur, frosted near-opaque fill, thin light border,
/// ambient accent glow inside, soft accent shadow outside.
class _VoiceGlassShell extends StatelessWidget {
  const _VoiceGlassShell({
    required this.theme,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(20, 18, 20, 18),
    this.sheet = false,
    this.glowActive = true,
  });

  final _VoiceTheme theme;
  final Widget child;
  final EdgeInsets padding;

  /// Sheets sit over readable content: stronger blur + fill so
  /// behind-text is never legible through them.
  final bool sheet;

  /// Forwarded to the ambient glow: animate only while
  /// listening/preparing, static otherwise.
  final bool glowActive;

  @override
  Widget build(BuildContext context) {
    final t = theme;
    // Lite graphics: no backdrop blur at all (the Community
    // sheet rule) and a fully opaque surface, so text stays
    // readable with zero blur cost; shadows shrink too.
    final lite = gfxOf(context) == 'lite';
    final body = Container(
        decoration: BoxDecoration(
          color: lite
              ? t.surface(sheet: true).withValues(alpha: 1)
              : t.surface(sheet: sheet),
          borderRadius: BorderRadius.circular(28),
          border: Border.all(
            color: t.fg.withValues(alpha: t.dark ? 0.16 : 0.09),
          ),
          boxShadow: lite
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 12,
                    offset: const Offset(0, 6),
                  ),
                ]
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 28,
                    offset: const Offset(0, 10),
                  ),
                  BoxShadow(
                    color: t.accent.withValues(
                        alpha: t.mono ? 0.10 : (t.dark ? 0.22 : 0.18)),
                    blurRadius: 38,
                    offset: const Offset(0, 12),
                  ),
                ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(28),
          child: Stack(
            children: [
              Positioned.fill(
                  child: _AmbientGlow(theme: t, active: glowActive)),
              Padding(padding: padding, child: child),
            ],
          ),
        ),
    );
    if (lite) return body;
    return LiquidGlass(radius: 28, blur: sheet ? 24 : 18, child: body);
  }
}

/// Filled theme-gradient pill ("Open settings" / "Try again").
class _GradientPill extends StatelessWidget {
  const _GradientPill({
    required this.theme,
    required this.label,
    required this.onTap,
  });

  final _VoiceTheme theme;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 52,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 22),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: theme.gradient,
            ),
            borderRadius: BorderRadius.circular(99),
            border: Border.all(
                color: theme.fg.withValues(alpha: 0.14)),
            boxShadow: [
              BoxShadow(
                color: theme.accent.withValues(alpha: 0.35),
                blurRadius: 22,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: theme.onAccent,
              fontSize: 16,
              fontWeight: FontWeight.w600,
              decoration: TextDecoration.none,
            ),
          ),
        ),
      ),
    );
  }
}

/// Claude-style listening card: springs up over the keyboard, live
/// transcript (partial words dimmed, settled words solid), waveform
/// bars reacting to voice level, cancel X / theme-gradient stop /
/// glass confirm. Card glow, waveform and buttons follow the app
/// accent (mono theme = black/white only).
class _VoiceCard extends StatefulWidget {
  const _VoiceCard({
    required this.lang,
    required this.contextHint,
    required this.onClose,
    required this.onConfirm,
    this.persistOnStart = false,
    this.onSheetOpenChanged,
    this.onEngineSession,
  });

  final VoiceLanguage lang;
  final String? contextHint;
  final VoidCallback onClose;
  final void Function(String text) onConfirm;

  /// Forwarded from [VoiceMicButton.onSheetOpenChanged]: fired
  /// around the in-card language-pill sheet.
  final ValueChanged<bool>? onSheetOpenChanged;

  /// Reports each engine session claim this card takes, so the
  /// owning button can cancel only this card's session.
  final ValueChanged<int>? onEngineSession;

  /// [lang] came from the picker and is not stored yet: persist
  /// it only after prepare/start first succeeds, so a failed
  /// load keeps the previously stored language.
  final bool persistOnStart;

  @override
  State<_VoiceCard> createState() => _VoiceCardState();
}

enum _CardPhase { preparing, listening, stopped, error }

class _VoiceCardState extends State<_VoiceCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spring;
  late final CurvedAnimation _springCurve;
  late final Animation<Offset> _slide;
  late final Animation<double> _scale;
  final _scroll = ScrollController();
  _CardPhase _phase = _CardPhase.preparing;
  String _error = '';
  bool _permission = false;
  int _generation = 0;
  bool _closed = false;
  late VoiceLanguage _lang = widget.lang;
  String _prefix = '';
  bool _pickerOpen = false;
  bool _switching = false;
  bool _starting = false;
  bool _confirming = false;

  /// Latest engine session claim this card took (null until its
  /// first start attempt). Every cancel from this card goes
  /// through [VoiceEngine.cancelSession] with this claim, so a
  /// stale card never cancels a newer session's mic.
  int? _engineSession;

  /// Sheet open/close pairing for the language-pill sheet,
  /// same contract as the button's first-use sheet.
  ValueChanged<bool>? _sheetCallback;
  bool _sheetNotified = false;

  void _notifySheetOpen(bool open) {
    if (open == _sheetNotified) return;
    _sheetNotified = open;
    final callback = _sheetCallback;
    if (!open) _sheetCallback = null;
    try {
      callback?.call(open);
    } catch (_) {}
  }

  Future<VoiceLanguage?> _showLanguageSheet() async {
    _sheetCallback = widget.onSheetOpenChanged;
    _notifySheetOpen(true);
    try {
      return await showVoiceLanguageSheet(context,
          currentCode: _lang.code);
    } finally {
      _notifySheetOpen(false);
    }
  }

  /// Start the engine in [_lang], recording the session claim
  /// synchronously (the claim is taken before start's first
  /// await) so cancel/close paths know this attempt's token
  /// even while the native start is still pending.
  Future<int> _startEngine() {
    final future = VoiceEngine.instance
        .start(_lang, contextHint: widget.contextHint);
    _engineSession = VoiceEngine.instance.sessionClaim;
    try {
      widget.onEngineSession?.call(_engineSession!);
    } catch (_) {}
    return future;
  }

  /// Language code picked but not yet persisted; stored only
  /// once that language is actually listening. Cleared on the
  /// first successful persist so a later switch is never
  /// overwritten by the initial pick.
  late String? _pendingPersistCode =
      widget.persistOnStart ? widget.lang.code : null;

  Future<void> _persistLang(String code) async {
    // Persisting the language now listening supersedes any
    // earlier pending pick.
    _pendingPersistCode = null;
    try {
      await VoicePackStore.instance.select(code);
    } catch (_) {}
  }

  String _joinText(String a, String b) =>
      [a.trim(), b.trim()].where((t) => t.isNotEmpty).join(' ');

  @override
  void initState() {
    super.initState();
    _spring = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    )..forward();
    _springCurve = CurvedAnimation(
      parent: _spring,
      curve: Curves.easeOutBack,
      reverseCurve: Curves.easeIn,
    );
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.18),
      end: Offset.zero,
    ).animate(_springCurve);
    _scale = Tween<double>(begin: 0.96, end: 1).animate(_springCurve);
    VoiceEngine.instance.transcript.addListener(_onTranscript);
    _begin();
  }

  @override
  void dispose() {
    _closed = true;
    _generation++;
    VoiceEngine.instance.transcript.removeListener(_onTranscript);
    _springCurve.dispose();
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
    // Double-tap retry must not race two prepare/start calls.
    if (_starting || _switching || _closed) return;
    _starting = true;
    final gen = ++_generation;
    setState(() {
      _phase = _CardPhase.preparing;
      _error = '';
      _permission = false;
    });
    try {
      final engine = VoiceEngine.instance;
      await engine.prepare(_lang);
      if (_closed || gen != _generation) return;
      final claim = await _startEngine();
      if (_closed || gen != _generation || !engine.ownsSession(claim)) {
        // Cancelled/disposed/superseded while starting: cancel
        // only if this attempt still owns the engine, so an
        // orphan mic never runs without UI and a newer
        // session's mic is never cancelled from here.
        await engine.cancelSession(claim);
        return;
      }
      if (mounted && !_closed && gen == _generation) {
        setState(() => _phase = _CardPhase.listening);
        // Prepare/start succeeded: only now may a picked
        // language replace the stored one.
        if (_pendingPersistCode == _lang.code) {
          await _persistLang(_lang.code);
        }
      }
    } on VoicePermissionException {
      if (mounted && !_closed && gen == _generation) {
        setState(() {
          _phase = _CardPhase.error;
          _permission = true;
          _error = tr('Microphone permission is needed for voice input.');
        });
      }
    } on VoiceException catch (e) {
      if (mounted && !_closed && gen == _generation) {
        setState(() {
          _phase = _CardPhase.error;
          _error = e.message;
        });
      }
    } catch (_) {
      if (mounted && !_closed && gen == _generation) {
        setState(() {
          _phase = _CardPhase.error;
          _error = tr('Voice input could not start.');
        });
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> _stop() async {
    if (_phase != _CardPhase.listening || _closed) return;
    final gen = _generation;
    setState(() => _phase = _CardPhase.preparing);
    try {
      await VoiceEngine.instance.stop();
    } catch (_) {
      // Never strand the card in preparing: the transcript so
      // far is still confirmable/cancellable below.
    }
    if (mounted && !_closed && gen == _generation) {
      setState(() => _phase = _CardPhase.stopped);
    }
  }

  Future<void> _confirm() async {
    if (_closed || _switching || _pickerOpen || _confirming) return;
    _confirming = true;
    try {
      if (_phase == _CardPhase.listening) {
        setState(() => _phase = _CardPhase.preparing);
        final result = await VoiceEngine.instance.stop();
        if (_closed) return;
        widget.onConfirm(_joinText(_prefix, result.full));
      } else {
        widget.onConfirm(_joinText(
            _prefix, VoiceEngine.instance.transcript.value.full));
      }
    } catch (_) {
      // A generic throw must not leave _confirming/phase stuck
      // with a dead check button: surface the error state,
      // cancel/retry stay live.
      if (mounted && !_closed) {
        setState(() {
          _phase = _CardPhase.error;
          _error = tr('Voice input could not start.');
        });
      }
    } finally {
      _confirming = false;
    }
  }

  /// Language pill tap: picker over the card. The current session
  /// keeps running while the picker is open, so backing out (or a
  /// failed/cancelled download) leaves the previous language
  /// listening exactly as before.
  Future<void> _switchLanguage() async {
    if (_closed || _pickerOpen || _switching || _starting) return;
    final genAtOpen = _generation;
    // Rebuild so the card glow, pulsing dot and waveform all
    // pause while the picker covers the card; they resume in
    // the finally below if still listening.
    setState(() => _pickerOpen = true);
    VoiceLanguage? picked;
    try {
      picked = await _showLanguageSheet();
    } finally {
      _pickerOpen = false;
      if (mounted && !_closed) setState(() {});
    }
    if (_closed || !mounted || picked == null) return;
    if (genAtOpen != _generation) return;
    if (picked.code == _lang.code &&
        _phase == _CardPhase.listening) {
      return;
    }
    // Do not persist yet: the picked language is stored only
    // after its prepare/start succeeds below. Dismissing the
    // sheet (null), closing the card, a permission error, or a
    // failed load falling back to the previous language all
    // leave the previously stored language untouched.
    if (_closed || !mounted || genAtOpen != _generation) return;
    final previous = _lang;
    final wasListening = _phase == _CardPhase.listening;
    final wasStopped = _phase == _CardPhase.stopped;
    _switching = true;
    final gen = ++_generation;
    setState(() {
      _phase = _CardPhase.preparing;
      _error = '';
      _permission = false;
    });
    try {
      final engine = VoiceEngine.instance;
      if (wasListening) {
        final result = await engine.stop();
        _prefix = _joinText(_prefix, result.full);
      } else if (wasStopped) {
        _prefix =
            _joinText(_prefix, engine.transcript.value.full);
      }
      if (_closed || gen != _generation) return;
      _lang = picked;
      await engine.prepare(_lang);
      // Stale after prepare: this attempt never started the
      // mic (the previous session was stopped above), so there
      // is nothing of its own to cancel — cancelling the engine
      // here could kill a newer session's mic.
      if (_closed || gen != _generation) return;
      final claim = await _startEngine();
      if (_closed || gen != _generation || !engine.ownsSession(claim)) {
        // Closed/superseded while starting: cancel only if
        // this attempt still owns the engine (orphan-mic guard
        // without touching a newer session).
        await engine.cancelSession(claim);
        return;
      }
      if (mounted) {
        setState(() => _phase = _CardPhase.listening);
        // Prepare/start succeeded: only now store the switch.
        await _persistLang(picked.code);
      }
    } on VoicePermissionException {
      if (_closed || gen != _generation) return;
      _lang = previous;
      if (mounted) {
        setState(() {
          _phase = _CardPhase.error;
          _permission = true;
          _error = tr('Microphone permission is needed for voice input.');
        });
      }
    } catch (_) {
      if (_closed || gen != _generation) return;
      // New pack would not start: fall back to the previous
      // language and keep listening rather than dead-ending.
      _lang = previous;
      try {
        await VoiceEngine.instance.prepare(_lang);
        // As above: no start yet in this attempt, nothing of
        // its own to cancel.
        if (_closed || gen != _generation) return;
        final claim = await _startEngine();
        if (_closed ||
            gen != _generation ||
            !VoiceEngine.instance.ownsSession(claim)) {
          await VoiceEngine.instance.cancelSession(claim);
          return;
        }
        if (mounted) {
          setState(() => _phase = _CardPhase.listening);
          // Fallback is listening in the previous language:
          // stored language stays that previous one (this also
          // stores it if it was the not-yet-persisted first
          // pick), never the language that failed.
          await _persistLang(previous.code);
        }
      } catch (_) {
        if (mounted && !_closed && gen == _generation) {
          setState(() {
            _phase = _CardPhase.error;
            _error = tr('Voice input could not start.');
          });
        }
      }
    } finally {
      _switching = false;
    }
  }

  void _cancel() {
    if (_closed) return;
    _closed = true;
    _generation++;
    // Close first, cancel the mic without blocking on it: a
    // hung native cancel must never trap the card on screen.
    // Only this card's own session: if a newer session claimed
    // the engine meanwhile, its mic stays untouched. No claim
    // yet (still preparing) means this card never started the
    // mic; its pending prepare returns on the generation check
    // above without starting.
    final claim = _engineSession;
    if (claim != null) {
      unawaited(VoiceEngine.instance.cancelSession(claim));
    }
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final transcript = VoiceEngine.instance.transcript.value;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final theme = _voiceTheme(context);
    final fg = theme.fg;
    final listening = _phase == _CardPhase.listening;
    final isError = _phase == _CardPhase.error;
    final hasText = _joinText(
            _prefix, _joinText(transcript.committed, transcript.partial))
        .isNotEmpty;
    return Positioned(
      left: 12,
      right: 12,
      bottom: keyboard + 12,
      child: FadeTransition(
        opacity: _spring,
        child: SlideTransition(
          position: _slide,
          child: ScaleTransition(
            scale: _scale,
            alignment: Alignment.bottomCenter,
            child: Material(
              type: MaterialType.transparency,
              child: _VoiceGlassShell(
                theme: theme,
                glowActive: !_pickerOpen &&
                    (_phase == _CardPhase.listening ||
                        _phase == _CardPhase.preparing),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        _PulsingDot(
                          // Paused while the language picker
                          // covers the card; resumes after it
                          // closes if still listening.
                          active: listening && !_pickerOpen,
                          dim: !listening && !isError,
                          color: theme.signal,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          switch (_phase) {
                            _CardPhase.preparing => tr('Preparing…'),
                            _CardPhase.listening => tr('Listening'),
                            _CardPhase.stopped => tr('Voice text'),
                            _CardPhase.error => tr('Voice input'),
                          },
                          style: TextStyle(
                            color: fg.withValues(alpha: 0.92),
                            fontSize: 15.5,
                            fontWeight: FontWeight.w600,
                            decoration: TextDecoration.none,
                          ),
                        ),
                        if (listening)
                          Text(
                            '  ·',
                            style: TextStyle(
                              color: fg.withValues(alpha: 0.45),
                              fontSize: 15.5,
                              fontWeight: FontWeight.w600,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        const Spacer(),
                        Semantics(
                          button: true,
                          enabled: !(_switching ||
                              _phase == _CardPhase.preparing),
                          label: tr('Speaking language'),
                          child: GestureDetector(
                            onTap: (_switching ||
                                    _phase == _CardPhase.preparing)
                                ? null
                                : _switchLanguage,
                            behavior: HitTestBehavior.opaque,
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 180),
                              opacity: (_switching ||
                                      _phase == _CardPhase.preparing)
                                  ? 0.45
                                  : 1,
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(
                                    12, 6, 8, 6),
                                decoration: BoxDecoration(
                                  color:
                                      theme.accent.withValues(alpha: 0.12),
                                  borderRadius:
                                      BorderRadius.circular(99),
                                  border: Border.all(
                                    color: theme.accent
                                        .withValues(alpha: 0.32),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      _lang.nativeName,
                                      style: TextStyle(
                                        color: fg,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        decoration: TextDecoration.none,
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    Icon(
                                      Icons.expand_more_rounded,
                                      size: 17,
                                      color: fg.withValues(alpha: 0.65),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    if (isError && _permission) ...[
                      Text(
                        tr('Microphone permission is needed'),
                        style: TextStyle(
                          color: fg,
                          fontSize: 22,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                          decoration: TextDecoration.none,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        tr('Please allow microphone access in settings '
                            'to use voice input.'),
                        style: TextStyle(
                          color: fg.withValues(alpha: 0.62),
                          fontSize: 15,
                          height: 1.4,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ] else if (isError)
                      Text(
                        _error,
                        style: TextStyle(
                          color: fg.withValues(alpha: 0.9),
                          fontSize: 17,
                          height: 1.35,
                          fontWeight: FontWeight.w600,
                          decoration: TextDecoration.none,
                        ),
                      )
                    else
                      AnimatedSize(
                        duration: const Duration(milliseconds: 280),
                        curve: Curves.easeOutCubic,
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                              minHeight: 58, maxHeight: 168),
                          child: SingleChildScrollView(
                            controller: _scroll,
                            child: RichText(
                              text: TextSpan(
                                style: TextStyle(
                                  color: fg,
                                  fontSize: 21,
                                  height: 1.35,
                                  fontWeight: FontWeight.w500,
                                  decoration: TextDecoration.none,
                                ),
                                children: [
                                  if (_prefix.isEmpty &&
                                      transcript.committed.isEmpty &&
                                      transcript.partial.isEmpty)
                                    TextSpan(
                                      text: _phase ==
                                              _CardPhase.preparing
                                          ? ''
                                          : tr('Say something…'),
                                      style: TextStyle(
                                        color: fg.withValues(alpha: 0.45),
                                        fontSize: 24,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  TextSpan(
                                      text: _joinText(_prefix,
                                          transcript.committed)),
                                  if (transcript.partial.isNotEmpty)
                                    TextSpan(
                                      text:
                                          '${(_prefix.isEmpty && transcript.committed.isEmpty) ? '' : ' '}${transcript.partial}',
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
                    const SizedBox(height: 16),
                    _Waveform(
                      // Paused (ticker settles and stops) while
                      // the picker covers the card, even though
                      // the session keeps listening underneath;
                      // resumes on picker close. idlePattern
                      // stays keyed to listening so the covered
                      // card decays to dots, not the idle art.
                      active: listening && !_pickerOpen,
                      color: theme.accent,
                      height: listening ? 56 : 44,
                      idlePattern: !listening,
                    ),
                    const SizedBox(height: 16),
                    if (isError)
                      Row(
                        children: [
                          _RoundButton(
                            icon: Icons.close_rounded,
                            fg: fg,
                            filled: false,
                            onTap: _cancel,
                            semantic: tr('Cancel'),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _GradientPill(
                              theme: theme,
                              label: _permission
                                  ? tr('Open settings')
                                  : tr('Try again'),
                              onTap: _permission
                                  ? () => VoiceEngine.instance
                                      .openAppSettings()
                                  : _begin,
                            ),
                          ),
                          if (_permission) ...[
                            const SizedBox(width: 12),
                            _RoundButton(
                              icon: Icons.refresh_rounded,
                              fg: fg,
                              filled: false,
                              onTap: _begin,
                              semantic: tr('Try again'),
                            ),
                          ],
                          const SizedBox(width: 12),
                          _RoundButton(
                            icon: Icons.check_rounded,
                            fg: fg,
                            filled: false,
                            onTap: null,
                            semantic: tr('Use this text'),
                          ),
                        ],
                      )
                    else
                      Row(
                        children: [
                          _RoundButton(
                            icon: Icons.close_rounded,
                            fg: fg,
                            filled: false,
                            onTap: _cancel,
                            semantic: tr('Cancel'),
                          ),
                          const Spacer(),
                          _RoundButton(
                            icon: Icons.stop_rounded,
                            fg: theme.onAccent,
                            filled: true,
                            gradient: theme.gradient,
                            glowColor: theme.accent,
                            size: 64,
                            iconSize: 27,
                            onTap: listening ? _stop : null,
                            semantic: tr('Stop'),
                          ),
                          const Spacer(),
                          _RoundButton(
                            icon: Icons.check_rounded,
                            fg: (hasText ||
                                    _phase == _CardPhase.stopped)
                                ? theme.accent
                                : fg,
                            filled: false,
                            tinted: hasText ||
                                _phase == _CardPhase.stopped,
                            accent: theme.accent,
                            onTap: (listening ||
                                    _phase == _CardPhase.stopped)
                                ? _confirm
                                : null,
                            semantic: tr('Use this text'),
                          ),
                        ],
                      ),
                    if (_permission)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          tr('Allow the microphone, then tap retry.'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: fg.withValues(alpha: 0.55),
                            fontSize: 13,
                            decoration: TextDecoration.none,
                          ),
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
  const _PulsingDot({
    required this.active,
    required this.color,
    this.dim = false,
  });
  final bool active;

  /// Theme signal colour (accent hue; fg in mono, B/W only).
  final Color color;

  /// Idle (preparing/stopped) dims the dot; error/permission
  /// keeps it solid like the reference card.
  final bool dim;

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
          width: 9,
          height: 9,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.color.withValues(
                alpha: widget.active
                    ? 0.55 + 0.45 * t
                    : (widget.dim ? 0.4 : 0.95)),
            boxShadow: widget.dim
                ? null
                : [
                    BoxShadow(
                      color: widget.color.withValues(
                          alpha: widget.active ? 0.35 * t : 0.35),
                      blurRadius: 8,
                      spreadRadius: 2,
                    ),
                  ],
          ),
        );
      },
    );
  }
}

/// Thin full-width bars reacting to voice level, spring-smoothed,
/// taller peaks toward the centre. Idle (permission/stopped/
/// player) shows a static gentle pattern instead of dead dots.
/// Lightweight: one CustomPaint, no blur, 50 ms level samples.
class _Waveform extends StatefulWidget {
  const _Waveform({
    required this.active,
    required this.color,
    this.height = 34,
    this.idlePattern = false,
    this.syntheticLevel,
  });
  final bool active;
  final Color color;
  final double height;
  final bool idlePattern;

  /// Playback has no mic level: while active, animate at this
  /// fixed level instead of settling to dots. Null = real level.
  final double? syntheticLevel;

  @override
  State<_Waveform> createState() => _WaveformState();
}

class _WaveformState extends State<_Waveform>
    with SingleTickerProviderStateMixin {
  double _target = 0;
  double _shown = 0;

  double get _effectiveTarget =>
      (widget.active && widget.syntheticLevel != null)
          ? widget.syntheticLevel!
          : _target;
  double _phase = 0;
  late final AnimationController _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..addListener(_tick);
    VoiceEngine.instance.level.addListener(_onLevel);
    _target = widget.active ? VoiceEngine.instance.level.value : 0;
    if (widget.active && _effectiveTarget > 0.008) _ticker.repeat();
  }

  void _onLevel() {
    // Late level events after stop/cancel/close must not revive
    // the ticker: only an active, mounted waveform reacts.
    if (!mounted || !widget.active) return;
    _target = VoiceEngine.instance.level.value.clamp(0.0, 1.0);
    // Silence does not restart a settled ticker; real voice does.
    if (_target > 0.008 && !_ticker.isAnimating) _ticker.repeat();
  }

  void _tick() {
    if (!mounted) {
      _ticker.stop();
      return;
    }
    // Fast attack, slower release: bars jump with the voice and
    // settle smoothly into silence. Phase gives each bar its own
    // motion so the whole row visibly dances, Claude-style.
    final target = _effectiveTarget;
    final rate = target > _shown ? 0.55 : 0.16;
    _shown += (target - _shown) * rate;
    if (target < 0.008 && _shown < 0.008) {
      // Settled in silence: freeze at dots, phase stops, ticker
      // stops. The next real level event restarts it.
      _shown = 0;
      setState(() {});
      _ticker.stop();
      return;
    }
    _phase += 0.22;
    setState(() {});
    if (!widget.active && _shown == 0) _ticker.stop();
  }

  @override
  void didUpdateWidget(_Waveform old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _target = VoiceEngine.instance.level.value.clamp(0.0, 1.0);
      if (_effectiveTarget > 0.008 && !_ticker.isAnimating) {
        _ticker.repeat();
      }
    } else if (!widget.active && old.active) {
      // Decay to the idle pattern, then the ticker stops itself
      // in _tick: no perpetual timer while idle/closed.
      _target = 0;
      if (_shown > 0 && !_ticker.isAnimating) _ticker.repeat();
    }
  }

  @override
  void dispose() {
    VoiceEngine.instance.level.removeListener(_onLevel);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: widget.height,
      child: CustomPaint(
        painter: _WaveformPainter(
          _shown,
          _phase,
          widget.color,
          active: widget.active,
          idlePattern: widget.idlePattern,
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter(
    this.level,
    this.phase,
    this.color, {
    required this.active,
    required this.idlePattern,
  });
  final double level;
  final double phase;
  final Color color;
  final bool active;
  final bool idlePattern;

  @override
  void paint(Canvas canvas, Size size) {
    final n = (size.width / 7).round().clamp(18, 56);
    final gap = size.width / n;
    final barWidth = math.min(3.0, gap * 0.42);
    final paint = Paint()..strokeCap = StrokeCap.round;
    var lv = math.pow(level.clamp(0.0, 1.0), 0.8).toDouble();
    // Tiny floor while listening: silence settles to dots,
    // it does not dance forever.
    if (active && lv < 0.03) lv = 0.03;
    for (var i = 0; i < n; i++) {
      // Centre envelope + per-bar phase variation.
      final envelope = 0.45 + 0.55 * math.sin(math.pi * (i + 0.5) / n);
      final double h;
      if (idlePattern && !active) {
        // Deterministic static pattern (permission card look):
        // varied heights, tapering to dots at both ends.
        final seed = (math.sin(i * 12.9898) * 43758.5453).abs() % 1.0;
        h = 3 + (size.height - 6) * envelope * (0.10 + 0.55 * seed);
      } else {
        final dance = 0.58 + 0.42 * math.sin(phase + i * 0.85).abs();
        h = 3 + (size.height - 5) * envelope * dance * lv;
      }
      paint.color =
          color.withValues(alpha: 0.55 + 0.45 * envelope);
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
      old.color != color ||
      old.level != level ||
      old.phase != phase ||
      old.active != active ||
      old.idlePattern != idlePattern;
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.fg,
    required this.filled,
    required this.onTap,
    required this.semantic,
    this.fillColor,
    this.gradient,
    this.glowColor,
    this.size = 52,
    this.iconSize = 24,
    this.tinted = false,
    this.accent,
  });

  final IconData icon;
  final Color fg;
  final bool filled;
  final Color? fillColor;

  /// Theme-gradient fill (stop / send). Wins over [filled].
  final List<Color>? gradient;
  final Color? glowColor;
  final double size;
  final double iconSize;

  /// Glass circle with accent tint (confirm when text is ready).
  final bool tinted;
  final Color? accent;
  final VoidCallback? onTap;
  final String semantic;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final tint = accent ?? fg;
    return Semantics(
      button: true,
      // A disabled check/stop/send must announce as disabled,
      // never as a tappable button that does nothing.
      enabled: enabled,
      label: semantic,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 180),
          opacity: enabled ? 1 : 0.38,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: gradient == null
                  ? (filled || tinted
                      ? null
                      : LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            fg.withValues(alpha: 0.12),
                            fg.withValues(alpha: 0.04),
                          ],
                        ))
                  : LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: gradient!,
                    ),
              color: gradient != null
                  ? null
                  : filled
                      ? (fillColor ?? Colors.white)
                      : tinted
                          ? tint.withValues(alpha: 0.16)
                          : null,
              border: Border.all(
                color: tinted
                    ? tint.withValues(alpha: 0.55)
                    : fg.withValues(alpha: 0.16),
                width: tinted ? 1.2 : 1,
              ),
              boxShadow: gradient != null || filled
                  ? [
                      BoxShadow(
                        color: (glowColor ?? Colors.black)
                            .withValues(alpha: 0.35),
                        blurRadius: 22,
                        offset: const Offset(0, 8),
                      ),
                    ]
                  : tinted
                      ? [
                          BoxShadow(
                            color: tint.withValues(alpha: 0.25),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ]
                      : null,
            ),
            child: Icon(icon, size: iconSize, color: fg),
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
/// progress; after that voice input works offline. The sheet never
/// persists the choice itself: each caller stores it only at its
/// own success point (Settings on return, dictation after its
/// prepare/start succeeds, transcript after a successful
/// transcribe), so dismissing the sheet at any moment (even
/// mid-download) or failing afterwards can never change the
/// stored language.
Future<VoiceLanguage?> showVoiceLanguageSheet(BuildContext context,
    {String? currentCode}) {
  return showModalBottomSheet<VoiceLanguage>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (context) =>
        _VoiceLanguageSheet(currentCode: currentCode),
  );
}

class _VoiceLanguageSheet extends StatefulWidget {
  const _VoiceLanguageSheet({this.currentCode});
  final String? currentCode;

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
  bool _closed = false;
  bool _picking = false;
  int _pickGen = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    // Dismissing the sheet cancels any in-flight download via
    // the isCancelled checks in VoicePackStore, and blocks any
    // language select/persist from the dismissed sheet.
    _closed = true;
    _pickGen++;
    super.dispose();
  }

  bool _stale(int gen) => _closed || !mounted || gen != _pickGen;

  Future<void> _refresh() async {
    final gen = _pickGen;
    final store = VoicePackStore.instance;
    try {
      await _refreshInner(gen, store);
    } catch (_) {
      // A failed readiness probe leaves rows un-highlighted;
      // the sheet stays dismissible and tappable.
    }
  }

  Future<void> _refreshInner(int gen, VoicePackStore store) async {
    // First time: pre-highlight the app language (bn/ja/en).
    _selected = widget.currentCode ??
        await store.selectedCode() ??
        (voiceLanguageByCode(language.value)?.code);
    if (_stale(gen)) return;
    for (final lang in voiceLanguages) {
      _ready[lang.code] = await store.isReady(lang);
      if (_stale(gen)) return;
    }
    if (mounted) setState(() {});
  }

  Future<void> _pick(VoiceLanguage lang) async {
    // Synchronous guard: double-tap must not run two picks
    // (the second pop could close the route underneath).
    if (_picking || _downloading != null || _closed) return;
    _picking = true;
    final gen = ++_pickGen;
    final store = VoicePackStore.instance;
    try {
      if (await store.isReady(lang)) {
        // Return the choice via the pop result only; the caller
        // persists it. Dismissed meanwhile = stale = no result,
        // no persist, previous language untouched.
        if (!_stale(gen)) Navigator.of(context).pop(lang);
        return;
      }
      if (_stale(gen)) return;
      setState(() {
        _downloading = lang.code;
        _progress = 0;
        _progressLabel = lang.nativeName;
        _error = '';
        _selected = lang.code;
      });
      await store.download(
        lang,
        onProgress: (p, label) {
          if (_stale(gen)) return;
          setState(() {
            _progress = p;
            _progressLabel = label;
          });
        },
        isCancelled: () => _stale(gen),
      );
      // Dismissed during download: download was cancelled above;
      // even if it raced to completion, never select/persist or
      // pop from a dismissed sheet.
      if (_stale(gen)) return;
      _ready[lang.code] = true;
      if (!_stale(gen)) Navigator.of(context).pop(lang);
    } on _DownloadCancelled {
      // Sheet dismissed: silent, no error, no selection. The
      // partial file stays resumable for a later attempt.
      _downloading = null;
    } on VoiceException catch (e) {
      if (!_stale(gen)) {
        setState(() {
          _downloading = null;
          _error = e.message;
        });
      }
    } catch (_) {
      if (!_stale(gen)) {
        setState(() {
          _downloading = null;
          _error = tr('Download failed.');
        });
      }
    } finally {
      _picking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = _voiceTheme(context);
    final fg = theme.fg;
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    final size = MediaQuery.sizeOf(context);
    final topPad = MediaQuery.paddingOf(context).top;
    // Keyboard open or closed, the sheet never overflows: cap
    // its height to the space above the keyboard and scroll
    // the language list inside (header stays fixed).
    final available = size.height - bottom - topPad - 24;
    final maxHeight = available > 0
        ? available.clamp(140.0, size.height * 0.92).toDouble()
        : size.height * 0.5;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 0, 12, 12 + bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: _VoiceGlassShell(
            theme: theme,
            sheet: true,
            glowActive: false,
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
                  VoiceMicIcon(size: 22, color: theme.accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Which language will you speak?'),
                      style: TextStyle(
                        color: fg,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        decoration: TextDecoration.none,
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
                  decoration: TextDecoration.none,
                ),
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final lang in voiceLanguages)
                _LanguageRow(
                  lang: lang,
                  fg: fg,
                  accent: theme.accent,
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
                  style: TextStyle(
                      color: theme.signal,
                      fontSize: 13.5,
                      decoration: TextDecoration.none),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                tr('Wi-Fi recommended for the first download.'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: fg.withValues(alpha: 0.5),
                  fontSize: 12.5,
                  decoration: TextDecoration.none,
                ),
              ),
                      const SizedBox(height: 6),
                      const VoiceLicenceNote(),
                    ],
                  ),
                ),
              ),
            ],
            ),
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
    required this.accent,
    required this.ready,
    required this.selected,
    required this.downloading,
    required this.progress,
    required this.progressLabel,
    required this.onTap,
  });

  final VoiceLanguage lang;
  final Color fg;
  final Color accent;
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
          color: selected
              ? accent.withValues(alpha: 0.14)
              : fg.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected
                ? accent.withValues(alpha: 0.45)
                : fg.withValues(alpha: 0.08),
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
                          decoration: TextDecoration.none,
                        ),
                      ),
                      Text(
                        ready
                            ? '${lang.name} · ${tr('Ready, works offline')}'
                            : '${lang.name} · ${lang.packMb + _vadMb} MB',
                        style: TextStyle(
                          color: fg.withValues(alpha: 0.55),
                          fontSize: 12.5,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ],
                  ),
                ),
                if (downloading)
                  Text(
                    '${(progress * 100).round()}%',
                    style: TextStyle(
                      color: accent,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      decoration: TextDecoration.none,
                    ),
                  )
                else if (ready)
                  Icon(Icons.check_circle_rounded, color: accent, size: 22)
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
                  valueColor: AlwaysStoppedAnimation<Color>(accent),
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
                    decoration: TextDecoration.none,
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
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final store = VoicePackStore.instance;
      _selected = await store.selectedCode();
      for (final lang in voiceLanguages) {
        _ready[lang.code] = await store.isReady(lang);
        _bytes[lang.code] = await store.packBytes(lang);
      }
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Future<void> _changeLanguage() async {
    if (_busy) return;
    _busy = true;
    try {
      final lang = await showVoiceLanguageSheet(context);
      // The sheet returns the choice; Settings persists it.
      // Backing out (null) changes nothing.
      if (lang != null) {
        try {
          await VoicePackStore.instance.select(lang.code);
        } catch (_) {}
        if (mounted) await _refresh();
      }
    } catch (_) {
    } finally {
      _busy = false;
    }
  }

  Future<void> _delete(VoiceLanguage lang) async {
    if (_busy) return;
    _busy = true;
    try {
      await VoicePackStore.instance.deletePack(lang);
      await VoiceEngine.instance.unload();
      if (mounted) await _refresh();
    } catch (_) {
    } finally {
      _busy = false;
    }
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
            VoiceMicIcon(size: 20, color: _voiceTheme(context).accent),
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
                Semantics(
                  button: true,
                  // Same pack names the row shows (hi/ur/mr share
                  // one file), so the delete target is announced.
                  label: '${tr('Delete')} '
                      '${voiceLanguages.where((l) => l.packFile == lang.packFile).map((l) => l.nativeName).join(' / ')}',
                  child: GestureDetector(
                    onTap: () => _delete(lang),
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(Icons.delete_outline_rounded,
                          color: fg.withValues(alpha: 0.7), size: 21),
                    ),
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
///
/// [onSheetOpenChanged] fires true when the speaking-language
/// sheet opens (first use, no ready pack) and false once it has
/// fully closed, on every path (pick, dismiss, error). Callers
/// covering the page ambient while a voice surface is up use it
/// for the sheet's cover depth.
class VoiceTranscriptButton extends StatefulWidget {
  const VoiceTranscriptButton({
    super.key,
    required this.audioUrl,
    required this.cacheId,
    this.contextHint,
    this.color,
    this.onSheetOpenChanged,
  });

  final String audioUrl;

  /// Stable message id for the transcript cache.
  final String cacheId;
  final String? contextHint;

  /// Bubble ink override: white on the own purple bubble, so
  /// pill, spinner, transcript and error stay readable there in
  /// every theme (mono included). Null = theme fg (other
  /// bubbles and standalone use).
  final Color? color;

  /// Language-sheet open/close, exact pair (see class doc).
  final ValueChanged<bool>? onSheetOpenChanged;

  @override
  State<VoiceTranscriptButton> createState() =>
      _VoiceTranscriptButtonState();
}

class _VoiceTranscriptButtonState extends State<VoiceTranscriptButton> {
  String? _text;
  bool _busy = false;
  bool _expanded = false;
  String _error = '';

  /// Language-sheet pairing: callback captured when the sheet
  /// opens, so the closing false always pairs with the opening
  /// true even if the widget is rebuilt with a different
  /// callback (or disposed) while the sheet is up. The false
  /// fires from the sheet await's finally, never from dispose:
  /// the sheet route outlives this button, so the cover must
  /// hold until the sheet itself closes.
  ValueChanged<bool>? _sheetCallback;
  bool _sheetNotified = false;

  void _notifySheetOpen(bool open) {
    if (open == _sheetNotified) return;
    _sheetNotified = open;
    final callback = _sheetCallback;
    if (!open) _sheetCallback = null;
    // A throwing listener must never trap the sheet/transcribe.
    try {
      callback?.call(open);
    } catch (_) {}
  }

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
      // A language picked in the sheet is not stored on pick:
      // it replaces the stored language only after the download
      // and transcribe below succeed. Dismissing the sheet, a
      // failed audio download, a failed/empty transcribe all
      // keep the previously stored language.
      var pickedInSheet = false;
      if (lang == null || !await store.isReady(lang)) {
        if (!mounted) return;
        _sheetCallback = widget.onSheetOpenChanged;
        _notifySheetOpen(true);
        try {
          lang = await showVoiceLanguageSheet(context);
        } finally {
          // Pick, dismiss and error all release the cover.
          _notifySheetOpen(false);
        }
        if (lang == null) return;
        pickedInSheet = true;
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
      // Transcribe succeeded: only now may the picked language
      // become the stored one.
      if (pickedInSheet) {
        try {
          await store.select(lang.code);
        } catch (_) {}
      }
      // Cache is best-effort: a prefs failure must never eat a
      // transcript that already succeeded — show the text anyway
      // (it just re-transcribes next time instead of hitting cache).
      try {
        await setPref(_cacheKey, text);
      } catch (_) {}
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
    // Own bubble passes white ink; other bubbles keep theme fg.
    final fg =
        widget.color ?? (dark ? Colors.white : const Color(0xFF131313));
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
                  // Explicit selection/handle/cursor colours from
                  // the same ink: default selection tokens can be
                  // beige/accent-tinted in mono. (No dialog or
                  // text field exists in this file to theme.)
                  child: Theme(
                    data: Theme.of(context).copyWith(
                      textSelectionTheme: TextSelectionThemeData(
                        selectionColor: fg.withValues(alpha: 0.35),
                        selectionHandleColor: fg,
                        cursorColor: fg,
                      ),
                    ),
                    child: SelectableText(
                      _text!,
                      selectionColor: fg.withValues(alpha: 0.35),
                      style: TextStyle(
                        color: fg.withValues(alpha: 0.92),
                        fontSize: 14.5,
                        height: 1.4,
                      ),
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
              style: TextStyle(
                  // Own purple bubble: white ink, not the theme
                  // signal hue (purple-on-purple / mono black).
                  color: widget.color ?? _voiceTheme(context).signal,
                  fontSize: 12.5),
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
  bool _starting = false;
  bool _closed = false;
  bool _popped = false;
  bool _permission = false;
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
    // Double-tap retry must not race two recorder starts.
    if (_starting || _busy || _closed || _recording) return;
    _starting = true;
    _timer?.cancel();
    _levelTimer?.cancel();
    _seconds = 0;
    _error = '';
    _permission = false;
    if (mounted) setState(() {});
    try {
      await VoiceEngine.instance.recordNoteStart();
      if (_closed || !mounted) {
        await VoiceEngine.instance.recordNoteCancel();
        return;
      }
      setState(() => _recording = true);
      _levelTimer = Timer.periodic(const Duration(milliseconds: 60),
          (_) async {
        final v = await VoiceEngine.instance.noteLevel();
        // Late level after stop/cancel must not revive waveform.
        if (_closed || !_recording) return;
        VoiceEngine.instance.level.value = v;
      });
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => _seconds++);
        if (_seconds >= 175) _send();
      });
    } on VoicePermissionException {
      if (mounted && !_closed) {
        setState(() {
          _permission = true;
          _error =
              tr('Microphone permission is needed for voice input.');
        });
      }
    } on VoiceException catch (e) {
      if (mounted && !_closed) setState(() => _error = e.message);
    } catch (_) {
      if (mounted && !_closed) {
        setState(() => _error = tr('Voice input could not start.'));
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> _send() async {
    if (_busy || _closed || !_recording) return;
    _closed = true;
    _busy = true;
    _timer?.cancel();
    _levelTimer?.cancel();
    VoiceEngine.instance.level.value = 0;
    try {
      final note = await VoiceEngine.instance.recordNoteStop();
      _recording = false;
      // Cancel may have popped the sheet while stopping: never
      // pop twice (the second pop would close the page under).
      if (mounted && !_popped) {
        _popped = true;
        Navigator.of(context)
            .pop((path: note.path, seconds: note.seconds));
      }
    } on VoiceException catch (e) {
      _sendFailed(e.message);
    } catch (_) {
      // Generic throw (incl. native-stop timeout): reset every
      // flag and show the error state. This sheet is
      // non-dismissible, so leaving _closed/_busy set here
      // trapped the user with dead cancel/retry buttons.
      _sendFailed(tr('Voice message could not be sent.'));
    }
  }

  void _sendFailed(String message) {
    _closed = false;
    _busy = false;
    _recording = false;
    if (mounted && !_popped) {
      setState(() => _error = message);
    }
  }

  void _cancel() {
    // Always closable: even while a send/stop is in flight or
    // after it failed. Only an already-popped sheet ignores it.
    if (_popped) return;
    _popped = true;
    _closed = true;
    _busy = false;
    _timer?.cancel();
    _levelTimer?.cancel();
    VoiceEngine.instance.level.value = 0;
    if (_recording) {
      _recording = false;
      // Fire-and-forget: a hung native cancel must not block
      // the pop and trap this non-dismissible sheet.
      unawaited(VoiceEngine.instance.recordNoteCancel());
    }
    if (mounted) Navigator.of(context).pop();
  }

  String get _clock =>
      '${_seconds ~/ 60}:${(_seconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final theme = _voiceTheme(context);
    final fg = theme.fg;
    final isError = _error.isNotEmpty;
    // Keyboard open (chat input still focused behind this
    // non-dismissible sheet): lift the sheet above the keyboard
    // and cap its height to the space left, like the language
    // sheet. Header/waveform scroll inside the cap while the
    // cancel/send row stays pinned below, always reachable.
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    final size = MediaQuery.sizeOf(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final available = size.height - bottom - topPad - 24;
    final maxHeight = available > 0
        ? available.clamp(140.0, size.height * 0.92).toDouble()
        : size.height * 0.5;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 0, 12, 12 + bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: _VoiceGlassShell(
            theme: theme,
            sheet: true,
            glowActive: _recording,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Flexible(
                  fit: FlexFit.loose,
                  child: SingleChildScrollView(
                    // Shrink-wrap: sheet keeps its natural height
                    // when space allows, scrolls only when the
                    // keyboard cap squeezes it.
                    shrinkWrap: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            _PulsingDot(
                              active: _recording,
                              dim: !_recording && !isError,
                              color: theme.signal,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _recording
                                  ? tr('Recording voice message')
                                  : tr('Voice message'),
                              style: TextStyle(
                                color: fg.withValues(alpha: 0.92),
                                fontSize: 15.5,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.none,
                              ),
                            ),
                            if (_recording)
                              Text(
                                '  ·  $_clock',
                                style: TextStyle(
                                  color: fg.withValues(alpha: 0.5),
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        if (isError && _permission) ...[
                          Text(
                            tr('Microphone permission is needed'),
                            style: TextStyle(
                              color: fg,
                              fontSize: 22,
                              height: 1.2,
                              fontWeight: FontWeight.w700,
                              decoration: TextDecoration.none,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            tr('Please allow microphone access in settings '
                                'to send voice messages.'),
                            style: TextStyle(
                              color: fg.withValues(alpha: 0.62),
                              fontSize: 15,
                              height: 1.4,
                              decoration: TextDecoration.none,
                            ),
                          ),
                          const SizedBox(height: 16),
                        ] else if (isError) ...[
                          Text(
                            _error,
                            style: TextStyle(
                              color: fg.withValues(alpha: 0.9),
                              fontSize: 17,
                              height: 1.35,
                              fontWeight: FontWeight.w600,
                              decoration: TextDecoration.none,
                            ),
                          ),
                          const SizedBox(height: 16),
                        ],
                        _Waveform(
                          active: _recording,
                          color: theme.accent,
                          height: _recording ? 56 : 44,
                          idlePattern: !_recording,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                if (isError)
                  Row(
                    children: [
                      _RoundButton(
                        icon: Icons.close_rounded,
                        fg: fg,
                        filled: false,
                        onTap: _cancel,
                        semantic: tr('Cancel'),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _GradientPill(
                          theme: theme,
                          label: _permission
                              ? tr('Open settings')
                              : tr('Try again'),
                          onTap: _permission
                              ? () => VoiceEngine.instance
                                  .openAppSettings()
                              : _begin,
                        ),
                      ),
                      if (_permission) ...[
                        const SizedBox(width: 12),
                        _RoundButton(
                          icon: Icons.refresh_rounded,
                          fg: fg,
                          filled: false,
                          onTap: _begin,
                          semantic: tr('Try again'),
                        ),
                      ],
                      const SizedBox(width: 12),
                      _RoundButton(
                        icon: Icons.check_rounded,
                        fg: fg,
                        filled: false,
                        onTap: null,
                        semantic: tr('Send voice message'),
                      ),
                    ],
                  )
                else
                  Row(
                    children: [
                      _RoundButton(
                        icon: Icons.close_rounded,
                        fg: fg,
                        filled: false,
                        onTap: _cancel,
                        semantic: tr('Cancel'),
                      ),
                      const Spacer(),
                      _RoundButton(
                        icon: Icons.send_rounded,
                        fg: theme.onAccent,
                        filled: true,
                        gradient: theme.gradient,
                        glowColor: theme.accent,
                        size: 64,
                        iconSize: 27,
                        onTap: _recording ? _send : null,
                        semantic: tr('Send voice message'),
                      ),
                      const Spacer(),
                      const SizedBox(width: 52),
                    ],
                  ),
                if (_permission)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      tr('Allow the microphone, then tap retry.'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: fg.withValues(alpha: 0.55),
                        fontSize: 13,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Voice-message bubble content: play/pause + tap-to-transcribe.
///
/// [color] is the bubble ink the caller paints text with: white
/// on the own purple bubble, theme fg on other bubbles. Own
/// waveform/transcript use that white (readable on purple in
/// every theme, mono included, where theme accent would be
/// purple-on-purple or black); other bubbles keep theme accent
/// waveform and theme fg transcript.
class VoiceNotePlayer extends StatefulWidget {
  const VoiceNotePlayer({
    super.key,
    required this.audioUrl,
    required this.cacheId,
    required this.color,
    this.own,
    this.onSheetOpenChanged,
  });

  final String audioUrl;
  final String cacheId;
  final Color color;

  /// Own (sent) bubble: play/pause circle is always the own
  /// purple gradient with a white icon, in every theme (mono
  /// included); other bubbles keep the theme gradient/onAccent.
  /// Pass explicitly where the caller knows — white ink alone
  /// cannot tell own from other in dark mono, where other
  /// bubbles also paint white. Null derives from white [color]
  /// for callers that do not pass it yet.
  final bool? own;

  /// Forwarded to the transcript button: fires true when its
  /// speaking-language sheet opens, false once fully closed
  /// (exact pair, every path), so the caller can hold the page
  /// ambient covered for exactly the sheet's lifetime.
  final ValueChanged<bool>? onSheetOpenChanged;

  @override
  State<VoiceNotePlayer> createState() => _VoiceNotePlayerState();
}

class _VoiceNotePlayerState extends State<VoiceNotePlayer> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final audioUrl = widget.audioUrl;
    final cacheId = widget.cacheId;
    final color = widget.color;
    final engine = VoiceEngine.instance;
    final theme = _voiceTheme(context);
    // Explicit own wins; the white-ink derivation is only the
    // fallback for callers not passing [VoiceNotePlayer.own]
    // (ambiguous in dark mono — see the field doc).
    final own = widget.own ?? (color == Colors.white);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<String?>(
          valueListenable: engine.playingNoteUrl,
          builder: (context, playing, _) {
            final isPlaying = playing == audioUrl;
            return Semantics(
              button: true,
              label: isPlaying
                  ? tr('Pause voice message')
                  : tr('Play voice message'),
              child: GestureDetector(
                onTap: () async {
                  if (_busy) return;
                  _busy = true;
                  try {
                    if (isPlaying) {
                      await engine.stopNote();
                    } else {
                      await engine.playNote(audioUrl);
                    }
                  } on VoiceException catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          _voiceSnackBar(context, e.message));
                    }
                  } catch (_) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                          _voiceSnackBar(
                              context,
                              tr('Voice message could not play.')));
                    }
                  } finally {
                    _busy = false;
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
                        // Own: always the own-message purple
                        // gradient (same colours as the own
                        // bubble), every theme incl. mono.
                        // Other: theme gradient.
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: own
                              ? const [
                                  Color(0xFF8B5CF6),
                                  Color(0xFF7C3AED),
                                ]
                              : theme.gradient,
                        ),
                        // Bubble ink border: white ring on own
                        // purple (mono light included, where fg
                        // would be black), theme fg on others.
                        border: Border.all(
                            color: (own ? Colors.white : color)
                                .withValues(alpha: 0.35)),
                        boxShadow: [
                          BoxShadow(
                            color: (own
                                    ? const Color(0xFF7C3AED)
                                    : theme.accent)
                                .withValues(alpha: 0.3),
                            blurRadius: 14,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      child: Icon(
                        isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        // Own: white icon on purple, always.
                        // Other: theme onAccent.
                        color: own ? Colors.white : theme.onAccent,
                        size: 23,
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 110,
                      child: _Waveform(
                        active: isPlaying,
                        // Own: white bars on purple. Other: theme
                        // accent (fg black/white in mono).
                        color: own ? Colors.white : theme.accent,
                        idlePattern: !isPlaying,
                        syntheticLevel: 0.4,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        VoiceTranscriptButton(
          audioUrl: audioUrl,
          cacheId: cacheId,
          // Own: white pill/transcript on purple. Other: null
          // keeps theme fg inside the transcript button.
          color: own ? Colors.white : null,
          onSheetOpenChanged: widget.onSheetOpenChanged,
        ),
      ],
    );
  }
}
