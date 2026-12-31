package com.onair.tv

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.File
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

/**
 * Native TinyASR bindings (libtinyasr_jni.so, built in CI from the
 * pinned dkaraush/tinyasr Rust static lib + tinyasr_jni.c).
 * Apache License 2.0; Silero VAD under MIT. See voice_input.dart for
 * the in-app licence notice.
 */
object TinyAsrNative {
    val available: Boolean = try {
        System.loadLibrary("tinyasr_jni")
        true
    } catch (t: Throwable) {
        false
    }

    external fun nativeVersion(): Int
    external fun nativeLoad(asrPath: String, vadPath: String, errOut: Array<String?>): Long
    external fun nativeFree(models: Long)
    external fun nativeSessionNew(models: Long, lang: String, context: String?, errOut: Array<String?>): Long
    external fun nativeSessionPush(session: Long, pcm: FloatArray): String?
    external fun nativeSessionFinish(session: Long): String?
    external fun nativeSessionFree(session: Long)
    external fun nativeFileNew(models: Long, lang: String, context: String?, errOut: Array<String?>): Long
    external fun nativeFilePush(file: Long, pcm: FloatArray)
    external fun nativeFileNext(file: Long): String?
    external fun nativeFileFinish(file: Long)
    external fun nativeFileFree(file: Long)
}

/**
 * Onair voice input bridge: offline speech-to-text on device.
 *
 * One dedicated worker thread owns the model, the live session and the
 * microphone, so native calls never race and the UI thread never
 * blocks. Dart: lib/voice_input.dart (shared mic component).
 *
 * Methods (channel "onair/tinyasr"):
 *   available() -> Boolean
 *   storageDir() -> String   (app-private pack folder, created)
 *   hasPermission() -> Boolean
 *   prepare(packPath, vadPath) -> Boolean   (loads model, ~seconds)
 *   start(lang, context?) -> Boolean        (mic + live session)
 *   stop() -> Boolean          (finishes, final event, then returns)
 *   cancel() -> Boolean        (discards the dictation)
 *   unload() -> Boolean        (frees model RAM)
 *   transcribeFile(path, packPath, vadPath, lang, context?) -> String
 * Events (channel "onair/tinyasr/events"): maps with "type":
 *   "events" + "json"  TinyASR commit/partial/eou JSON array
 *   "level"  + "value" microphone level 0..1 for the waveform
 *   "final"  + "json"  finish JSON array
 *   "error"  + "message"
 */
object TinyAsrChannel {
    private const val SAMPLE_RATE = 16000
    private const val CHUNK_SAMPLES = 2560 // 160 ms per push
    private const val MAX_NOTE_SECONDS = 600
    private const val PERMISSION_REQUEST = 4711

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val recording = AtomicBoolean(false)
    private val discard = AtomicBoolean(false)
    // Claimed synchronously in start() so two rapid starts (or a
    // start during transcription / note recording) cannot both
    // queue a microphone session.
    private val sessionActive = AtomicBoolean(false)
    private val stopRequested = AtomicBoolean(false)
    private val transcribing = AtomicBoolean(false)

    @Volatile private var sink: EventChannel.EventSink? = null
    @Volatile private var activityRef: java.lang.ref.WeakReference<Activity>? = null

    // Worker-thread only state.
    private var models: Long = 0L
    private var loadedPack: String? = null
    private var session: Long = 0L
    private val pendingStops = mutableListOf<MethodChannel.Result>()
    private var noteRecorder: MediaRecorder? = null
    private var noteFile: File? = null
    private var noteStartedAt: Long = 0L
    private var notePlayer: MediaPlayer? = null
    @Volatile private var playingUrl: String? = null

    fun register(engine: FlutterEngine, act: Activity) {
        activityRef = java.lang.ref.WeakReference(act)
        MethodChannel(engine.dartExecutor.binaryMessenger, "onair/tinyasr")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "available" -> result.success(TinyAsrNative.available)
                    "storageDir" -> {
                        val dir = File((activityRef?.get() ?: act).filesDir, "tinyasr")
                        if (!dir.exists()) dir.mkdirs()
                        result.success(dir.absolutePath)
                    }
                    "hasPermission" -> result.success(
                        hasPermission(activityRef?.get() ?: act))
                    "prepare" -> prepare(
                        call.argument<String>("packPath"),
                        call.argument<String>("vadPath"), result)
                    "start" -> start(
                        call.argument<String>("lang"),
                        call.argument<String>("context"),
                        call.argument<String>("packPath"),
                        call.argument<String>("vadPath"), result)
                    "openAppSettings" -> {
                        try {
                            val intent = android.content.Intent(
                                android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                android.net.Uri.parse(
                                    "package:" + (activityRef?.get() ?: act).packageName))
                            intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                            (activityRef?.get() ?: act).startActivity(intent)
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                    "stop" -> stop(result, discardResult = false)
                    "cancel" -> stop(result, discardResult = true)
                    "unload" -> unload(result)
                    "recordNoteStart" -> recordNoteStart(
                        activityRef?.get() ?: act, result)
                    "recordNoteStop" -> recordNoteStop(result)
                    "recordNoteCancel" -> recordNoteCancel(result)
                    "noteLevel" -> succeed(result, noteLevel())
                    "playNote" -> playNote(call.argument<String>("url"), result)
                    "stopNote" -> stopNote(result)
                    "transcribeFile" -> transcribeFile(
                        call.argument<String>("path"),
                        call.argument<String>("packPath"),
                        call.argument<String>("vadPath"),
                        call.argument<String>("lang"),
                        call.argument<String>("context"), result)
                    else -> result.notImplemented()
                }
            }
        EventChannel(engine.dartExecutor.binaryMessenger, "onair/tinyasr/events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    sink = events
                }
                override fun onCancel(args: Any?) {
                    sink = null
                }
            })
    }

    private fun hasPermission(act: Activity): Boolean =
        ContextCompat.checkSelfPermission(act, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun emit(map: Map<String, Any?>) {
        val s = sink ?: return
        main.post { try { s.success(map) } catch (_: Throwable) {} }
    }

    private fun succeed(result: MethodChannel.Result, value: Any?) {
        main.post { try { result.success(value) } catch (_: Throwable) {} }
    }

    private fun fail(result: MethodChannel.Result, code: String, message: String) {
        main.post { try { result.error(code, message, null) } catch (_: Throwable) {} }
    }

    /** Worker thread: load (or reuse) the model for [packPath]. */
    private fun ensureModel(packPath: String, vadPath: String): String? {
        if (!TinyAsrNative.available) return "Voice engine is not available on this device."
        if (models != 0L && loadedPack == packPath) return null
        if (models != 0L) {
            TinyAsrNative.nativeFree(models)
            models = 0L
            loadedPack = null
        }
        val err = arrayOfNulls<String>(1)
        val handle = TinyAsrNative.nativeLoad(packPath, vadPath, err)
        if (handle == 0L) return err[0] ?: "Could not load the voice pack."
        models = handle
        loadedPack = packPath
        return null
    }

    private fun prepare(packPath: String?, vadPath: String?, result: MethodChannel.Result) {
        if (packPath.isNullOrEmpty() || vadPath.isNullOrEmpty()) {
            fail(result, "BAD_ARGS", "Missing voice pack path.")
            return
        }
        if (sessionActive.get() || transcribing.get()) {
            fail(result, "BUSY", "Voice input is already listening.")
            return
        }
        worker.execute {
            try {
                val error = ensureModel(packPath, vadPath)
                if (error == null) succeed(result, true) else fail(result, "LOAD", error)
            } catch (t: Throwable) {
                fail(result, "LOAD", t.message ?: "Could not load the voice pack.")
            }
        }
    }

    private fun start(lang: String?, context: String?,
                      packPath: String?, vadPath: String?,
                      result: MethodChannel.Result) {
        val act = activityRef?.get()
        if (act == null) {
            fail(result, "NO_ACTIVITY", "Voice input is not ready yet.")
            return
        }
        if (lang.isNullOrEmpty()) {
            fail(result, "BAD_ARGS", "Missing language.")
            return
        }
        if (!hasPermission(act)) {
            ActivityCompat.requestPermissions(
                act, arrayOf(Manifest.permission.RECORD_AUDIO), PERMISSION_REQUEST)
            fail(result, "PERMISSION", "Microphone permission is needed for voice input.")
            return
        }
        if (packPath.isNullOrEmpty() || vadPath.isNullOrEmpty()) {
            fail(result, "BAD_ARGS", "Missing voice pack path.")
            return
        }
        if (noteRecorder != null || transcribing.get() ||
            !sessionActive.compareAndSet(false, true)) {
            fail(result, "BUSY", "Voice input is already listening.")
            return
        }
        discard.set(false)
        stopRequested.set(false)
        worker.execute { runSession(lang, context, packPath, vadPath, result) }
    }

    /** Worker thread: mic -> TinyASR session -> events, until stop. */
    private fun runSession(lang: String, context: String?,
                           packPath: String, vadPath: String,
                           startResult: MethodChannel.Result) {
        var recorder: AudioRecord? = null
        var started = false
        try {
            // Model load inside the session task: prepare/start are
            // atomic on the worker, nothing can swap the model
            // between them.
            val loadError = ensureModel(packPath, vadPath)
            if (loadError != null) {
                fail(startResult, "LOAD", loadError)
                return
            }
            val err = arrayOfNulls<String>(1)
            val handle = TinyAsrNative.nativeSessionNew(models, lang, context, err)
            if (handle == 0L) {
                fail(startResult, "SESSION", err[0] ?: "Could not start voice input.")
                return
            }
            session = handle

            val minBuffer = AudioRecord.getMinBufferSize(
                SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            val bufferBytes = maxOf(minBuffer, SAMPLE_RATE * 2)
            recorder = try {
                AudioRecord(
                    MediaRecorder.AudioSource.VOICE_RECOGNITION, SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                    bufferBytes)
            } catch (t: Throwable) {
                null
            }
            if (recorder == null || recorder.state != AudioRecord.STATE_INITIALIZED) {
                fail(startResult, "MIC", "Microphone could not be opened.")
                return
            }

            if (stopRequested.get()) {
                // Stopped while the model was loading: never open
                // the microphone.
                succeed(startResult, true)
                return
            }
            recording.set(true)
            started = true
            succeed(startResult, true)
            val shorts = ShortArray(CHUNK_SAMPLES)
            val floats = FloatArray(CHUNK_SAMPLES)
            var lastLevelAt = 0L
            var smoothedLevel = 0.0
            var readErrors = 0
            recorder.startRecording()
            while (recording.get() && !stopRequested.get()) {
                val read = recorder.read(shorts, 0, CHUNK_SAMPLES)
                if (read <= 0) {
                    // Any persistent read error ends the session;
                    // never busy-spin on a dead recorder.
                    if (++readErrors >= 5) break
                    Thread.sleep(20)
                    continue
                }
                readErrors = 0
                var sum = 0.0
                for (i in 0 until read) {
                    val v = shorts[i] / 32768f
                    floats[i] = v
                    sum += (v * v).toDouble()
                }
                val now = System.currentTimeMillis()
                if (now - lastLevelAt >= 50) {
                    lastLevelAt = now
                    // dB mapping: normal speech RMS is only
                    // ~0.01-0.05, so a linear gain left the
                    // waveform as still dots. -52 dB (silence)
                    // -> 0, -10 dB (loud) -> 1.
                    val rms = sqrt(sum / read)
                    val db = 20.0 * log10(max(rms, 1e-5))
                    val target = ((db + 52.0) / 42.0).coerceIn(0.0, 1.0)
                    val rate = if (target > smoothedLevel) 0.65 else 0.30
                    smoothedLevel += (target - smoothedLevel) * rate
                    emit(mapOf("type" to "level",
                               "value" to smoothedLevel))
                }
                val pcm = if (read == CHUNK_SAMPLES) floats else floats.copyOf(read)
                val json = TinyAsrNative.nativeSessionPush(session, pcm)
                if (!json.isNullOrEmpty() && json != "[]") {
                    emit(mapOf("type" to "events", "json" to json))
                }
            }
        } catch (t: Throwable) {
            if (!started) {
                fail(startResult, "SESSION",
                     t.message ?: "Voice input could not start.")
            } else {
                emit(mapOf("type" to "error",
                           "message" to (t.message ?: "Voice input stopped.")))
            }
        } finally {
            try {
                try { recorder?.stop() } catch (_: Throwable) {}
                try { recorder?.release() } catch (_: Throwable) {}
                val finalJson = if (session != 0L) {
                    try {
                        TinyAsrNative.nativeSessionFinish(session)
                    } catch (_: Throwable) {
                        null
                    }
                } else null
                if (session != 0L) {
                    try { TinyAsrNative.nativeSessionFree(session) }
                    catch (_: Throwable) {}
                    session = 0L
                }
                if (started && !discard.get()) {
                    emit(mapOf("type" to "final", "json" to (finalJson ?: "[]")))
                }
            } finally {
                recording.set(false)
                sessionActive.set(false)
                val pending = synchronized(this) {
                    val copy = pendingStops.toList()
                    pendingStops.clear()
                    copy
                }
                for (p in pending) succeed(p, true)
            }
        }
    }

    private fun stop(result: MethodChannel.Result, discardResult: Boolean) {
        if (!sessionActive.get()) {
            succeed(result, false)
            return
        }
        discard.set(discardResult)
        stopRequested.set(true)
        // Every stop/cancel result is completed by the session
        // loop (or the fallback below), exactly once each.
        synchronized(this) { pendingStops.add(result) }
        recording.set(false)
        worker.execute {
            // Runs after runSession finishes on this same worker
            // thread; if our result is still pending, answer here
            // so Dart never hangs.
            val stillOurs = synchronized(this) { pendingStops.remove(result) }
            if (stillOurs) succeed(result, true)
        }
    }

    private fun unload(result: MethodChannel.Result) {
        if (sessionActive.get()) {
            discard.set(true)
            stopRequested.set(true)
            recording.set(false)
        }
        worker.execute {
            try {
                if (models != 0L) {
                    TinyAsrNative.nativeFree(models)
                    models = 0L
                    loadedPack = null
                }
                succeed(result, true)
            } catch (t: Throwable) {
                models = 0L
                loadedPack = null
                succeed(result, true)
            }
        }
    }

    // -- Community voice notes: record AAC, play back by URL. -------
    // Upload/send lives in Dart (community.dart); transcription is
    // transcribeFile above. Recording cap 3 minutes keeps the file
    // far under the upload size limit.

    private fun recordNoteStart(act: Activity, result: MethodChannel.Result) {
        if (!hasPermission(act)) {
            ActivityCompat.requestPermissions(
                act, arrayOf(Manifest.permission.RECORD_AUDIO), PERMISSION_REQUEST)
            fail(result, "PERMISSION", "Microphone permission is needed for voice messages.")
            return
        }
        if (sessionActive.get() || transcribing.get() || noteRecorder != null) {
            fail(result, "BUSY", "Voice input is already listening.")
            return
        }
        var localRecorder: MediaRecorder? = null
        var localFile: File? = null
        try {
            val dir = File(act.filesDir, "tinyasr")
            if (!dir.exists()) dir.mkdirs()
            val file = File(dir, "note_${System.currentTimeMillis()}.m4a")
            localFile = file
            val recorder = if (android.os.Build.VERSION.SDK_INT >= 31) {
                MediaRecorder(act)
            } else {
                @Suppress("DEPRECATION") MediaRecorder()
            }
            recorder.setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
            recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            recorder.setAudioSamplingRate(SAMPLE_RATE)
            recorder.setAudioChannels(1)
            recorder.setAudioEncodingBitRate(32000)
            recorder.setMaxDuration(180_000)
            recorder.setOutputFile(file.absolutePath)
            localRecorder = recorder
            recorder.prepare()
            recorder.start()
            noteRecorder = recorder
            noteFile = file
            noteStartedAt = System.currentTimeMillis()
            succeed(result, true)
        } catch (t: Throwable) {
            try { localRecorder?.release() } catch (_: Throwable) {}
            try { localFile?.delete() } catch (_: Throwable) {}
            noteRecorder = null
            noteFile = null
            fail(result, "MIC", t.message ?: "Microphone could not be opened.")
        }
    }

    private fun finishNoteRecorder(): Pair<File?, Long> {
        val recorder = noteRecorder
        val file = noteFile
        val seconds = (System.currentTimeMillis() - noteStartedAt) / 1000
        noteRecorder = null
        noteFile = null
        if (recorder != null) {
            try { recorder.stop() } catch (_: Throwable) {}
            try { recorder.release() } catch (_: Throwable) {}
        }
        return file to seconds
    }

    private fun recordNoteStop(result: MethodChannel.Result) {
        val (file, seconds) = finishNoteRecorder()
        if (file == null || !file.exists() || file.length() == 0L || seconds < 1) {
            try { file?.delete() } catch (_: Throwable) {}
            fail(result, "TOO_SHORT", "Voice message was too short.")
            return
        }
        succeed(result, mapOf(
            "path" to file.absolutePath,
            "seconds" to seconds.toInt(),
            "bytes" to file.length().toInt()))
    }

    private fun recordNoteCancel(result: MethodChannel.Result) {
        val (file, _) = finishNoteRecorder()
        try { file?.delete() } catch (_: Throwable) {}
        succeed(result, true)
    }

    private fun noteLevel(): Double {
        val recorder = noteRecorder ?: return 0.0
        return try {
            val peak = recorder.maxAmplitude / 32768.0
            val db = 20.0 * log10(max(peak, 1e-5))
            ((db + 52.0) / 42.0).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            0.0
        }
    }

    private fun playNote(url: String?, result: MethodChannel.Result) {
        if (url.isNullOrEmpty()) {
            fail(result, "BAD_ARGS", "Missing voice message.")
            return
        }
        stopPlayer()
        try {
            val player = MediaPlayer()
            player.setDataSource(url)
            player.setOnPreparedListener { if (notePlayer === player) it.start() }
            player.setOnCompletionListener {
                if (notePlayer === player) {
                    playingUrl = null
                    emit(mapOf("type" to "playState", "url" to url, "playing" to false))
                    stopPlayer()
                }
            }
            player.setOnErrorListener { _, _, _ ->
                if (notePlayer === player) {
                    playingUrl = null
                    emit(mapOf("type" to "playState", "url" to url, "playing" to false))
                    stopPlayer()
                }
                true
            }
            notePlayer = player
            playingUrl = url
            player.prepareAsync()
            emit(mapOf("type" to "playState", "url" to url, "playing" to true))
            succeed(result, true)
        } catch (t: Throwable) {
            stopPlayer()
            fail(result, "PLAY", t.message ?: "Voice message could not play.")
        }
    }

    private fun stopPlayer() {
        val player = notePlayer
        notePlayer = null
        playingUrl = null
        if (player != null) {
            try { player.stop() } catch (_: Throwable) {}
            try { player.release() } catch (_: Throwable) {}
        }
    }

    private fun stopNote(result: MethodChannel.Result) {
        val url = playingUrl
        stopPlayer()
        if (url != null) {
            emit(mapOf("type" to "playState", "url" to url, "playing" to false))
        }
        succeed(result, true)
    }

    private fun transcribeFile(
        path: String?, packPath: String?, vadPath: String?,
        lang: String?, context: String?, result: MethodChannel.Result
    ) {
        if (path.isNullOrEmpty() || packPath.isNullOrEmpty() ||
            vadPath.isNullOrEmpty() || lang.isNullOrEmpty()) {
            fail(result, "BAD_ARGS", "Missing voice note details.")
            return
        }
        if (sessionActive.get() || !transcribing.compareAndSet(false, true)) {
            fail(result, "BUSY", "Voice input is already listening.")
            return
        }
        worker.execute {
            try {
                val loadError = ensureModel(packPath, vadPath)
                if (loadError != null) {
                    fail(result, "LOAD", loadError)
                    return@execute
                }
                val pcm = decodeTo16kMono(path)
                if (pcm.isEmpty()) {
                    fail(result, "DECODE", "This voice message could not be read.")
                    return@execute
                }
                val err = arrayOfNulls<String>(1)
                val file = TinyAsrNative.nativeFileNew(models, lang, context, err)
                if (file == 0L) {
                    fail(result, "SESSION", err[0] ?: "Could not transcribe.")
                    return@execute
                }
                val words = StringBuilder()
                fun drain() {
                    while (true) {
                        val json = TinyAsrNative.nativeFileNext(file) ?: break
                        appendWords(words, json)
                    }
                }
                try {
                    var offset = 0
                    val chunk = SAMPLE_RATE * 5
                    while (offset < pcm.size) {
                        val end = minOf(offset + chunk, pcm.size)
                        TinyAsrNative.nativeFilePush(
                            file, pcm.copyOfRange(offset, end))
                        drain()
                        offset = end
                    }
                    TinyAsrNative.nativeFileFinish(file)
                    drain()
                } finally {
                    TinyAsrNative.nativeFileFree(file)
                }
                succeed(result, words.toString().trim())
            } catch (t: Throwable) {
                fail(result, "TRANSCRIBE", t.message ?: "Transcription failed.")
            } finally {
                transcribing.set(false)
            }
        }
    }

    private fun appendWords(out: StringBuilder, json: String) {
        try {
            val arr = JSONArray(json)
            for (i in 0 until arr.length()) {
                val text = arr.optJSONObject(i)?.optString("text") ?: continue
                if (text.isEmpty()) continue
                if (out.isNotEmpty() && !out.endsWith(" ") &&
                    !out.endsWith("\n")) out.append(' ')
                out.append(text)
            }
        } catch (_: Throwable) {
            // A malformed drain chunk must not lose the whole note.
        }
    }

    /**
     * Decode any Android-supported audio file to 16 kHz mono float.
     * Resamples incrementally (never holds the full-rate signal),
     * caps output at MAX_NOTE_SECONDS of 16 kHz audio, and gives
     * up on a stalled decoder instead of spinning forever.
     */
    private fun decodeTo16kMono(path: String): FloatArray {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            var track = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val f = extractor.getTrackFormat(i)
                val mime = f.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    track = i
                    format = f
                    break
                }
            }
            val fmt = format ?: return FloatArray(0)
            extractor.selectTrack(track)
            val mime = fmt.getString(MediaFormat.KEY_MIME) ?: return FloatArray(0)
            var srcRate = if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE))
                fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE) else SAMPLE_RATE
            var channels = if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT))
                fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT) else 1
            var floatPcm = false

            val codec = MediaCodec.createDecoderByType(mime)
            try {
                codec.configure(fmt, null, null, 0)
                codec.start()
                val out = FloatGrower()
                val maxOut = SAMPLE_RATE * MAX_NOTE_SECONDS
                val info = MediaCodec.BufferInfo()
                var inputDone = false
                var outputDone = false
                // Incremental linear resampler state.
                var prevSample = 0f
                var havePrev = false
                var srcPos = 0.0   // source index of next output
                var srcIndex = 0L  // source index of current sample
                var stallRounds = 0
                fun feed(sample: Float) {
                    if (!havePrev) {
                        prevSample = sample
                        havePrev = true
                        srcIndex = 0
                        if (out.size < maxOut) out.add(sample)
                        srcPos = srcRate.toDouble() / SAMPLE_RATE
                        return
                    }
                    srcIndex++
                    while (srcPos <= srcIndex.toDouble() && out.size < maxOut) {
                        val frac = (srcPos - (srcIndex - 1)).toFloat()
                            .coerceIn(0f, 1f)
                        out.add(prevSample + (sample - prevSample) * frac)
                        srcPos += srcRate.toDouble() / SAMPLE_RATE
                    }
                    prevSample = sample
                }
                while (!outputDone && out.size < maxOut) {
                    var progressed = false
                    if (!inputDone) {
                        val inIndex = codec.dequeueInputBuffer(10_000)
                        if (inIndex >= 0) {
                            progressed = true
                            val inBuf = codec.getInputBuffer(inIndex)
                            val size = if (inBuf != null)
                                extractor.readSampleData(inBuf, 0) else -1
                            if (size < 0) {
                                codec.queueInputBuffer(
                                    inIndex, 0, 0, 0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputDone = true
                            } else {
                                codec.queueInputBuffer(
                                    inIndex, 0, size,
                                    extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }
                    val outIndex = codec.dequeueOutputBuffer(info, 10_000)
                    when {
                        outIndex >= 0 -> {
                            progressed = true
                            val outBuf = codec.getOutputBuffer(outIndex)
                            if (outBuf != null && info.size > 0) {
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                outBuf.order(ByteOrder.LITTLE_ENDIAN)
                                val ch = maxOf(channels, 1)
                                if (floatPcm) {
                                    val floats = outBuf.asFloatBuffer()
                                    val frames = floats.remaining() / ch
                                    for (frame in 0 until frames) {
                                        var acc = 0f
                                        for (c in 0 until ch) {
                                            acc += floats.get(frame * ch + c)
                                        }
                                        feed(acc / ch)
                                        if (out.size >= maxOut) break
                                    }
                                } else {
                                    val shorts = outBuf.asShortBuffer()
                                    val frames = shorts.remaining() / ch
                                    for (frame in 0 until frames) {
                                        var acc = 0f
                                        for (c in 0 until ch) {
                                            acc += shorts.get(frame * ch + c) / 32768f
                                        }
                                        feed(acc / ch)
                                        if (out.size >= maxOut) break
                                    }
                                }
                            }
                            codec.releaseOutputBuffer(outIndex, false)
                            if (info.flags and
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                                outputDone = true
                            }
                        }
                        outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            progressed = true
                            val f = codec.outputFormat
                            if (f.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                                srcRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            }
                            if (f.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                                channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                            }
                            floatPcm = f.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                                f.getInteger(MediaFormat.KEY_PCM_ENCODING) ==
                                    AudioFormat.ENCODING_PCM_FLOAT
                        }
                    }
                    if (progressed) {
                        stallRounds = 0
                    } else if (++stallRounds > 300) {
                        // ~6 s with no input consumed and no output:
                        // corrupt file, stop instead of wedging the
                        // voice worker forever.
                        break
                    }
                }
                return out.toArray()
            } finally {
                try { codec.stop() } catch (_: Throwable) {}
                codec.release()
            }
        } finally {
            extractor.release()
        }
    }

    private class FloatGrower {
        private var data = FloatArray(16000 * 10)
        var size = 0
            private set

        fun add(v: Float) {
            if (size == data.size) data = data.copyOf(data.size * 2)
            data[size++] = v
        }

        fun toArray(): FloatArray = data.copyOf(size)
    }
}
