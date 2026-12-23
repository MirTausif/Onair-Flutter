package com.onair.tv

import android.content.Intent
import android.app.Activity
import android.app.AlertDialog
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.IntentFilter
import android.graphics.drawable.Icon
import android.util.Rational
import kotlin.math.roundToInt
import android.graphics.Color
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.graphics.drawable.GradientDrawable
import android.view.TextureView
import android.widget.TextView
import androidx.media3.common.VideoSize
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import android.content.res.Configuration
import android.os.Build
import android.view.Gravity
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.media3.common.C
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.ui.AspectRatioFrameLayout
import android.os.Bundle
import android.view.View
import android.view.WindowManager
import android.widget.Toast
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import android.net.Uri
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlayerActivity : Activity() {
    private var player: ExoPlayer? = null
    private var playerView: PlayerView? = null
    private var bar: View? = null
    private var locked = false
    private var current = 0
    private var last = -1
    private var ratio = 0f // 0 = the video's own shape
    private var heading: TextView? = null
    private var booster: android.media.audiofx.LoudnessEnhancer? = null
    private var stalls = 0 // times this channel stopped to buffer
    private var failures = 0 // consecutive source failures (auto-next cap)
    // Delayed auto-next generation: any manual move / retry / item
    // transition invalidates a pending fallback, so it cannot yank
    // playback away 700 ms after the user already acted.
    private var fallbackGen = 0
    private var fallbackTarget = -1 // item the pending fallback seeks to
    private var wasReady = false
    private val sleeper = Handler(Looper.getMainLooper())
    private val sleep = Runnable { panel?.dismiss(); finish() }
    private var panel: android.app.Dialog? = null
    private val subs = ExternalSubs(this, { player }, { playerView })
    private var errorBox: android.widget.LinearLayout? = null
    private var shortsMode = false
    private var resumeAfterPick = false
    private var errorText: TextView? = null
    private var pipReceiver: BroadcastReceiver? = null
    // SHA-256 of the queue urls: identifies the queue a saved
    // index/position belongs to without storing the urls themselves.
    private var queueKey = ""
    // Custom glass overlay (old-player parity): no ExoPlayer
    // default controller anywhere; these are its live parts.
    private var uiVisible = true
    private var playButton: Button? = null
    private var prevButton: Button? = null
    private var nextButton: Button? = null
    private var seekBackButton: Button? = null
    private var seekFwdButton: Button? = null
    private var seekBar: android.widget.SeekBar? = null
    private var timeLabel: TextView? = null
    private var liveBadge: TextView? = null
    private var spinner: android.widget.ProgressBar? = null
    private var swipeLabel: TextView? = null // brightness/volume %
    private var swipeMode = 0 // 0 undecided, 1 brightness, 2 volume
    private var swipeAccum = 0f
    private var swipeVolFrac = 0f // sub-step volume remainder
    private val hideSwipe = Runnable { swipeLabel?.visibility = View.GONE }
    private var centreCluster: View? = null
    private var scrubbing = false
    private var totalFailures = 0 // engine log: every source failure
    private var lastError = "" // engine log: last PlaybackException
    private val hideUiRunnable = Runnable {
        if (player?.isPlaying == true && !locked) hideUi()
    }
    private val overlayTick = object : Runnable {
        override fun run() {
            if (player == null || isDestroyed) return
            refreshOverlay()
            sleeper.postDelayed(this, 400L)
        }
    }

    // SharedPreferences getters ClassCast on a wrong-typed stored
    // value (Dart set() writes strings; native restore writes
    // Int/Long): one bad key crashed onCreate/onStop/remember.
    private fun prefStr(p: android.content.SharedPreferences, k: String): String? =
        try { p.getString(k, null) } catch (e: Exception) { null }

    // Landing/embed HTML (Vidara/LuluVid/FileMoon /e/… and the other
    // known embed hosts, /e|embed|player/ pages, .html/.php pages)
    // is never media: ExoPlayer answers it with
    // ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED. Dart resolves embeds
    // to the actual file first (show_fetch resolveLandingOptions,
    // bridge gate); this native gate drops any that still arrive so
    // the queue auto-nexts to a real stream instead of an error
    // dialog. A direct media extension in the path always wins, and
    // extension-less live/HLS URLs on unknown hosts stay. Keep in
    // sync with show_fetch isLandingEmbedUrl / bridge.dart.
    private fun isLandingEmbedUrl(url: String): Boolean {
        val uri = try { Uri.parse(url.trim()) } catch (e: Exception) { return false }
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme != "http" && scheme != "https") return false
        val host = uri.host?.lowercase() ?: return false
        val path = (uri.path ?: "").lowercase()
        if (Regex("""\.(m3u8|mp4|mkv|webm|mpd|m4v|mov|ts)$""").containsMatchIn(path) ||
            path.contains("/videoplayback") ||
            (path.endsWith("/get_video") &&
                Regex("""(^|\.)streamtape\.[a-z]+$""").containsMatchIn(host))) {
            return false
        }
        if (Regex(
                """(^|\.)(vidara\.[a-z]+|luluvid\.[a-z]+|lulustream\.[a-z]+|""" +
                """filemoon\.[a-z]+|morencius\.com|vidhide[a-z]*\.[a-z]+|""" +
                """streamwish\.[a-z]+|cloudwish\.[a-z]+|turbovidhls\.com|""" +
                """turbocloud\.[a-z]+|vidmoly\.[a-z]+|abyss\.[a-z]+|strmup\.cc|""" +
                """listeamed\.net|mixdrop\.[a-z]+|m1xdrop\.bz|dood[a-z]*\.[a-z]+|""" +
                """dooood\.[a-z]+|myvidplay\.com|streamtape\.[a-z]+|voe\.[a-z]+|""" +
                """earnvid\.[a-z]+|surrit\.[a-z]+|fc2stream\.tv|mostplayer\.com|""" +
                """vidcloudz\.[a-z]+|mycloudz\.cc|savedvids\.com|vide0\.net|""" +
                """streamhihi\.com|maxstream\.org|zumivids\.com|javhdz\.today)$""")
                .containsMatchIn(host)) {
            return true
        }
        return Regex("""/(e|embed|player)/[a-z0-9._~%/-]+$""").containsMatchIn(path) ||
            path.contains("/embed-") ||
            Regex("""\.(html?|php|aspx|jsp)$""").containsMatchIn(path)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Predictive back (API 33+ opt-in / Android 15 target-35
        // default): onBackPressed is not called there, so a locked
        // player would finish on back instead of asking to unlock.
        // Same handler, both paths (see BrowserActivity).
        if (Build.VERSION.SDK_INT >= 33) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                android.window.OnBackInvokedCallback { handleBack() })
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= 28) window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        // A null/blank element (bridge list with a hole) NPEd the
        // queue hash / MediaItem build; blank keeps index alignment
        // and fails as a source, auto-next moves past it.
        val rawUrls = intent.getStringArrayListExtra("urls")
            ?.map { it ?: "" }
        // Names may be shorter than urls (bridge callers): pad, never crash.
        val rawNames = intent.getStringArrayListExtra("names") ?: arrayListOf()
        if (rawUrls.isNullOrEmpty()) {
            finish()
            return
        }
        // Drop landing/embed HTML from the queue (names/referers stay
        // aligned via keptIndices): it can only parse-error, and the
        // next real stream must play instead of an error dialog.
        val keptIndices = rawUrls.indices.filter { !isLandingEmbedUrl(rawUrls[it]) }
        if (keptIndices.isEmpty()) {
            toast("সরাসরি stream পাওয়া যায়নি, অন্য source দেখুন")
            finish()
            return
        }
        val urls = keptIndices.map { rawUrls[it] }
        // Cap names: a huge title was toasted whole on every
        // transition and stored whole as a Wrapped-stats key.
        val names = keptIndices.map { (rawNames.getOrNull(it) ?: "").take(300) }
        val settings = getSharedPreferences("onair", Context.MODE_PRIVATE)
        queueKey = try {
            java.security.MessageDigest.getInstance("SHA-256")
                .digest(urls.joinToString("\n").toByteArray(Charsets.UTF_8))
                .joinToString("") { "%02x".format(it) }
        } catch (e: Exception) { "" }
        // Process-death / recreation relaunch (savedInstanceState set):
        // prefer the saved index+position over the original intent
        // extras, which still point at where playback first started.
        // A fresh play tap has no saved state, so intent always wins
        // there and a stale pref can never hijack a new queue. The
        // bundle is this activity's own; the pref fallback must match
        // this exact queue (queueKey) to be trusted.
        // Intent index is in the unfiltered queue: land on that item
        // if it survived, else the next surviving stream (or the last).
        val wantedIndex = intent.getIntExtra("index", 0)
            .coerceIn(0, rawUrls.size - 1)
        var startIndex = keptIndices.indexOfFirst { it >= wantedIndex }
            .takeIf { it >= 0 } ?: (urls.size - 1)
        var startPosMs = intent.getLongExtra("startMs", 0L).coerceAtLeast(0L)
        // True only when a saved VOD position was applied (not for a
        // live index-only restore, where startMs is the intent's
        // live-sync offset and keeps its original handling below).
        var restoredPos = false
        if (savedInstanceState != null) {
            if (savedInstanceState.containsKey("restoreIndex")) {
                startIndex = savedInstanceState.getInt("restoreIndex")
                    .coerceIn(0, urls.size - 1)
                if (savedInstanceState.containsKey("restorePosMs")) {
                    startPosMs = savedInstanceState.getLong("restorePosMs")
                        .coerceAtLeast(0L)
                    restoredPos = true
                }
            } else if (queueKey.isNotEmpty() &&
                prefStr(settings, "playerRestoreKey") == queueKey) {
                startIndex = (try { settings.getInt("playerRestoreIndex", startIndex) }
                    catch (e: Exception) { startIndex })
                    .coerceIn(0, urls.size - 1)
                val savedPos = try { settings.getLong("playerRestorePosMs", -1L) }
                    catch (e: Exception) { -1L }
                if (savedPos >= 0L) { startPosMs = savedPos; restoredPos = true }
            }
        }
        val agent = ScopedHttpDataSourceFactory.cleanHeaderValue(
            prefStr(settings, "userAgent"))
            .ifEmpty { "Mozilla/5.0 (Linux; Android 13) Chrome/120 Mobile Safari/537.36" }
        // Per-play headers (bridge) win over the global Referer
        // setting. Per-item referers (bridge `referers`, mixed-source
        // queues) win over the single queue referer and switch on
        // media-item transition below. All of it goes through the
        // scoped factory: credentials never leak cross-host on
        // auto-next (see ScopedHttpDataSourceFactory).
        val rawReferers = intent.getStringArrayListExtra("referers") ?: arrayListOf()
        // Same landing filter as urls/names, so a referer never shifts
        // onto the next source.
        val referers = keptIndices.map { rawReferers.getOrNull(it) ?: "" }
        val perItemReferer = referers.any {
            ScopedHttpDataSourceFactory.cleanReferer(it) != null
        }
        val playHeaders = mutableMapOf<String, String>()
        ScopedHttpDataSourceFactory.cleanReferer(
            prefStr(settings, "referer"))
            ?.let { playHeaders["Referer"] = it }
        if (!perItemReferer) {
            ScopedHttpDataSourceFactory.cleanReferer(
                intent.getStringExtra("referer"))
                ?.let { playHeaders["Referer"] = it }
        }
        @Suppress("UNCHECKED_CAST", "DEPRECATION")
        (intent.getSerializableExtra("headers") as? Map<*, *>)
            ?.forEach { (k, v) ->
                // Unchecked cast: a null/non-String entry NPEd here.
                val key = k as? String; val value = v as? String
                if (!key.isNullOrBlank() && !value.isNullOrBlank())
                    playHeaders[key] = value
            }
        val credentialHosts = setOfNotNull(
            ScopedHttpDataSourceFactory.hostOf(urls[startIndex]),
            ScopedHttpDataSourceFactory.hostOf(playHeaders["Referer"]),
            ScopedHttpDataSourceFactory.hostOf(referers.getOrNull(startIndex)))
        val http = ScopedHttpDataSourceFactory(agent, playHeaders, credentialHosts)
        if (perItemReferer) {
            http.setItemReferer(referers.getOrNull(startIndex))
        }
        // Build can throw on a phone with no usable codec/provider:
        // toast + finish instead of crashing onCreate (Kick/YouTube/
        // Show all land here through the bridge play call).
        val p = try {
            ExoPlayer.Builder(this)
                .setMediaSourceFactory(DefaultMediaSourceFactory(DefaultDataSource.Factory(this, http)))
                .build()
        } catch (e: Exception) {
            toast("এই ফোনে player চালু করা যায়নি")
            finish()
            return
        }
        player = p
        // Duck/pause for calls and other apps; keep CPU+network awake
        // for background/screen-off play (WAKE_LOCK is in the manifest).
        p.setAudioAttributes(
            androidx.media3.common.AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build(), true)
        p.setWakeMode(C.WAKE_MODE_NETWORK)
        if (prefStr(settings, "boost") == "1") {
            try {
                val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
                val session = audio.generateAudioSessionId()
                // Create the enhancer first: a bad session id (-1)
                // assigned to the player before the throw could
                // break audio for the whole queue.
                booster = android.media.audiofx.LoudnessEnhancer(session).apply {
                    setTargetGain(800) // +8 dB
                    enabled = true
                }
                p.audioSessionId = session
            } catch (e: Exception) {
                Toast.makeText(this, "এই ফোনে volume boost চালু হলো না", Toast.LENGTH_SHORT).show()
            }
        }
        val chosen = prefStr(settings, "quality")?.toIntOrNull()
        // Data saver never goes above 480p.
        val limit = if (prefStr(settings, "dataSaver") == "1") minOf(chosen ?: 480, 480) else chosen
        // A tampered/legacy quality pref of 0 or negative made
        // setMaxVideoSize throw in onCreate before first frame.
        limit?.takeIf { it > 0 }?.let {
            p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                .setMaxVideoSize(Int.MAX_VALUE, it).build()
        }
        // Shorts queue (bridge shorts=true): portrait + fill-crop + loop
        // the queue, so a vertical reel auto-advances and repeats like
        // Javtiful. Inline-in-PageView autoplay still needs a platform
        // view; this is the existing-bridge preparation for it.
        val shorts = intent.getBooleanExtra("shorts", false)
        shortsMode = shorts
        if (shorts) {
            requestedOrientation =
                android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            p.repeatMode = Player.REPEAT_MODE_ALL
        }
        // Workflow-written layout: a drifted/missing player_view
        // threw InflateException/ClassCast here, after the player
        // was built. Release it and leave cleanly.
        val view = try {
            layoutInflater.inflate(R.layout.player_view, null) as PlayerView
        } catch (e: Exception) {
            try { p.release() } catch (_: Exception) { }
            player = null
            toast("এই ফোনে player চালু করা যায়নি")
            finish()
            return
        }
        if (shorts) view.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_ZOOM
        // Old-player parity: the ExoPlayer default controller
        // (white centre pause, channel up/down, its own seekbar)
        // is OFF; the custom glass overlay below is the only UI.
        view.useController = false
        view.setShowBuffering(PlayerView.SHOW_BUFFERING_NEVER)
        view.player = p
        playerView = view
        view.subtitleView?.apply {
            fun faded(hex: String, alpha: Int): Int {
                val base = try { Color.parseColor(hex) } catch (e: Exception) { Color.WHITE }
                return Color.argb(alpha.coerceIn(0, 255),
                    Color.red(base), Color.green(base), Color.blue(base))
            }
            val color = faded(prefStr(settings, "subColor") ?: "#FFFFFF",
                prefStr(settings, "subAlpha")?.toIntOrNull() ?: 255)
            val window = faded(prefStr(settings, "subWin") ?: "#000000",
                prefStr(settings, "subWinA")?.toIntOrNull() ?: 0)
            val back = faded(prefStr(settings, "subBgColor") ?: "#000000",
                (prefStr(settings, "subBg")?.toIntOrNull() ?: 0).coerceIn(0, 255))
            val edge = when (prefStr(settings, "subEdge")) {
                "0" -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_NONE
                "1" -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_OUTLINE
                // Raised/Depressed have no CaptionStyleCompat type;
                // drop shadow is the closest readable rendering.
                else -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_DROP_SHADOW
            }
            setApplyEmbeddedStyles(false)
            setStyle(androidx.media3.ui.CaptionStyleCompat(color, back, window, edge, Color.BLACK,
                when (prefStr(settings, "subFont")) {
                    "1" -> android.graphics.Typeface.SANS_SERIF
                    "2" -> android.graphics.Typeface.SERIF
                    "3" -> android.graphics.Typeface.MONOSPACE
                    "4" -> android.graphics.Typeface.create("casual", android.graphics.Typeface.NORMAL)
                    "5" -> android.graphics.Typeface.create("cursive", android.graphics.Typeface.NORMAL)
                    // Small caps has no Android typeface family; sans
                    // is the closest (preview shows the casing).
                    "6" -> android.graphics.Typeface.SANS_SERIF
                    else -> null
                }))
            setFractionalTextSize(androidx.media3.ui.SubtitleView.DEFAULT_TEXT_SIZE_FRACTION *
                // "NaN" parses as a Float and coerceIn passes it
                // through; a NaN text size broke subtitle layout.
                (prefStr(settings, "subSize")?.toFloatOrNull()
                    ?.takeIf { it.isFinite() } ?: 1f)
                    .coerceIn(0.25f, 4f))
        }
        val start = prefStr(settings, "aspect")?.toIntOrNull() ?: 0
        // Shorts fill-crop must win over the saved aspect (this used to
        // overwrite the ZOOM set above, letterboxing vertical reels).
        view.resizeMode = if (shorts) AspectRatioFrameLayout.RESIZE_MODE_ZOOM else when (start) {
            1, 7 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
            2, 8 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
            else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
        }
        ratio = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9).getOrElse(start) { 0f }
        // Right vertical glass icon rail (old player, landscape):
        // Quality/Audio/Subtitle/Aspect/Speed/PiP/Lock/Info/More.
        // Items are inserted in rail order whatever order the
        // wiring below creates them in; the rail scrolls on short
        // landscape screens so no item is ever unreachable.
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
        }
        val railOrder = listOf("Quality", "Audio", "Subtitle", "Aspect",
            "Speed", "PiP", "Lock", "Info", "More")
        fun button(text: String, action: () -> Unit) {
            // Old rail: icon-only glass circles, no text labels
            // (8sp labels under 9 items read as clutter and made
            // the rail scroll). Long-press/a11y names the item.
            val item = glassCircle("", 40, 14f) { action() }.apply {
                tag = text
                contentDescription = text
                icon(this, text, 9)
                setOnLongClickListener { toast(text); true }
            }
            val mine = railOrder.indexOf(text)
            var at = row.childCount
            for (i in 0 until row.childCount) {
                val other = railOrder.indexOf(row.getChildAt(i).tag as? String ?: "")
                if (other > mine) { at = i; break }
            }
            row.addView(item, at, LinearLayout.LayoutParams(dp(40), dp(40)).apply {
                setMargins(0, dp(3), 0, dp(3))
            })
        }
        // Secondary actions live in one More menu (right glass sheet).
        val more = mutableListOf<Pair<String, () -> Unit>>()
        fun extra(text: String, action: () -> Unit) { more.add(text to action) }
        button("Quality") { pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto") }
        button("Audio") { pick(C.TRACK_TYPE_AUDIO, "Audio", "Auto") }
        button("Subtitle") {
            choose("Subtitles", listOf("Off", "Tracks in this stream", "Search online",
                "Load from device (.srt / .vtt)", "Translate to Bangla",
                "Translate to Japanese", "Shift 0.5s earlier", "Shift 0.5s later")) {
                when (it) {
                    0 -> {
                        subs.clear()
                        p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
                    }
                    // Clear external subs only when a track is really
                    // picked: cancelling the sheet used to lose them.
                    1 -> pick(C.TRACK_TYPE_TEXT, "Subtitle", "Off") { subs.clear() }
                    2 -> searchSubs()
                    3 -> {
                        resumeAfterPick = p.isPlaying
                        try {
                            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), 41)
                        } catch (e: Exception) {
                            // No documents provider: toast, not crash;
                            // playback was never paused for the picker.
                            resumeAfterPick = false
                            toast("File বাছার app পাওয়া যায়নি")
                        }
                    }
                    4 -> subs.translate("bn")
                    5 -> subs.translate("ja")
                    6 -> { subs.shift(-500); toast("Subtitle 0.5s earlier") }
                    else -> { subs.shift(500); toast("Subtitle 0.5s later") }
                }
            }
        }
        var aspect = start
        button("Aspect") {
            val labels = listOf("Original / Fit", "Stretch", "Fill (crop to fill)", "1:1", "4:3", "16:9", "21:9",
                "Smart stretch (cut black borders)", "Crop (zoomed)", "Auto")
            val ratios = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9, 0f, 0f, 0f)
            choose("Aspect ratio", labels, aspect) {
                aspect = it
                view.resizeMode = when (it) {
                    1, 7 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
                    2, 8 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
                    else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
                }
                ratio = ratios[it]
                applyRatio(p.videoSize)
                zoom(if (it == 8) 1.2f else 1f, if (it == 8) 1.2f else 1f)
                if (it == 7) view.postDelayed({ cutBorders() }, 300)
            }
        }
        extra("Mute") {
            p.volume = if (p.volume > 0f) 0f else 1f
            toast(if (p.volume > 0f) "Sound on" else "Muted")
        }
        extra("Mirror") {
            val surface = view.videoSurfaceView ?: return@extra
            surface.scaleX = -surface.scaleX
        }
        extra("Enhance") {
            choose("Quality enhancer (colour and contrast)", listOf("Off", "Low", "Medium", "High")) {
                enhance(it)
            }
        }
        if (Build.VERSION.SDK_INT >= 26) button("PiP") {
            try {
                enterPictureInPictureMode(pipParams())
            } catch (e: Exception) {
                Toast.makeText(this, "এই ফোনে PiP চালু করা যায়নি", Toast.LENGTH_SHORT).show()
            }
        }
        val night = View(this).apply {
            setBackgroundColor(Color.argb(140, 0, 0, 0))
            visibility = View.GONE
        }
        row.setPadding(0, dp(6), 0, dp(6))
        val scroll = android.widget.ScrollView(this).apply {
            // Top-anchored, never centre-anchored: a centred child
            // taller than the landscape screen clips its first and
            // last items beyond reach (Audio/More cut in screenshot).
            addView(row, FrameLayout.LayoutParams(-2, -2, Gravity.TOP or Gravity.CENTER_HORIZONTAL))
            isVerticalScrollBarEnabled = false
            isFillViewport = false
            overScrollMode = View.OVER_SCROLL_NEVER
        }
        // Title top-left with a glass back button (old player).
        val name = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 15f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            setShadowLayer(6f, 0f, 1f, Color.BLACK)
            // Dark glass pill: bare title collided with the
            // channel logo burned into the video (1+1 screenshot).
            background = GradientDrawable().apply {
                cornerRadius = dp(20).toFloat()
                setColor(Color.argb(80, 12, 12, 18))
                setStroke(dp(1), Color.argb(90, 255, 255, 255))
            }
            setPadding(dp(14), dp(7), dp(14), dp(7))
            maxWidth = (resources.displayMetrics.widthPixels * 0.62f).toInt()
            text = names.getOrNull(startIndex) ?: ""
        }
        heading = name
        val head = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            // Old frame: back is a glass CIRCLE, not a pill.
            addView(glassCircle("‹", 40, 20f) { finish() }
                .also { it.contentDescription = "Back" },
                LinearLayout.LayoutParams(dp(40), dp(40)))
            addView(name, LinearLayout.LayoutParams(-2, -2).apply {
                setMargins(dp(8), 0, 0, 0)
            })
        }
        // Centre cluster: prev/next channel (queue only) flanking
        // glass -10s/+10s around the big glass play/pause.
        val centre = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            fun add(b: Button, size: Int, gap: Int) = addView(b,
                LinearLayout.LayoutParams(dp(size), dp(size)).apply {
                    setMargins(dp(gap), 0, dp(gap), 0)
                })
            prevButton = glassCircle("∧", 44, 20f) {
                if (p.hasPreviousMediaItem()) { p.seekToPreviousMediaItem(); p.play() }
                showUi()
            }.also { it.contentDescription = "Previous channel"; add(it, 44, 5) }
            seekBackButton = glassCircle("-10s", 48, 12f) { seekBy(-10_000L); showUi() }
                .also { it.contentDescription = "Back 10 seconds"; add(it, 48, 7) }
            playButton = glassCircle("❚❚", 64, 22f) { togglePlay() }
                .also { it.contentDescription = "Play or pause"; add(it, 64, 7) }
            seekFwdButton = glassCircle("+10s", 48, 12f) { seekBy(10_000L); showUi() }
                .also { it.contentDescription = "Forward 10 seconds"; add(it, 48, 7) }
            nextButton = glassCircle("∨", 44, 20f) {
                if (p.hasNextMediaItem()) { p.seekToNextMediaItem(); p.play() }
                showUi()
            }.also { it.contentDescription = "Next channel"; add(it, 44, 5) }
        }
        centreCluster = centre
        // Bottom glass panel: seekbar + current/duration, LIVE
        // badge on live streams (seekbar only when a DVR window
        // gives a real duration).
        val times = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 13f
            text = "0:00 / 0:00"
        }
        timeLabel = times
        val badge = TextView(this).apply {
            // Old frame: plain red LIVE text in the bottom bar,
            // not a filled red pill.
            text = "LIVE"
            textSize = 12f
            setTextColor(Color.rgb(255, 59, 48))
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            setShadowLayer(4f, 0f, 1f, Color.BLACK)
            visibility = View.GONE
        }
        liveBadge = badge
        val seek = android.widget.SeekBar(this).apply {
            max = 1000
            // Thin old-player track: the stock SeekBar drew a
            // thick white slab across the bottom panel.
            fun track(color: Int) = GradientDrawable().apply {
                cornerRadius = dp(2).toFloat()
                setColor(color)
                setSize(0, dp(3))
            }
            // Layer ids are mandatory: without android.R.id.background
            // / progress the SeekBar never clips by progress and the
            // white track stretched over the whole view height (the
            // thick white slab in Ruposh's screenshot). Insets keep
            // the 3dp track centred in the taller touch area.
            progressDrawable = android.graphics.drawable.LayerDrawable(arrayOf(
track(Color.argb(70, 255, 255, 255)),
                android.graphics.drawable.ClipDrawable(
                    track(Color.WHITE), Gravity.START,
                    android.graphics.drawable.ClipDrawable.HORIZONTAL))).apply {
                setId(0, android.R.id.background)
                setId(1, android.R.id.progress)
                setLayerInset(0, 0, dp(5), 0, dp(5))
                setLayerInset(1, 0, dp(5), 0, dp(5))
            }
            thumb = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setSize(dp(13), dp(13))
                setColor(Color.WHITE)
                setStroke(dp(1), Color.argb(120, 0, 0, 0))
            }
            thumbOffset = dp(6)
            splitTrack = false
            setPadding(dp(6), dp(10), dp(6), dp(10))
            setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(bar: android.widget.SeekBar, v: Int, user: Boolean) {
                    if (user && p.duration > 0) {
                        val at = p.duration * v / 1000
                        times.text = "${fmtTime(at)} / ${fmtTime(p.duration)}"
                    }
                }
                override fun onStartTrackingTouch(bar: android.widget.SeekBar) {
                    scrubbing = true
                    sleeper.removeCallbacks(hideUiRunnable)
                }
                override fun onStopTrackingTouch(bar: android.widget.SeekBar) {
                    scrubbing = false
                    if (p.duration > 1000L) {
                        val at = (p.duration * bar.progress / 1000)
                            .coerceIn(0L, p.duration - 1000L)
                        p.seekTo(at)
                    }
                    showUi()
                }
            })
        }
        seekBar = seek
        val bottom = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            background = sheet()
            setPadding(dp(14), dp(2), dp(14), dp(2))
            addView(times)
            addView(seek, LinearLayout.LayoutParams(0, -2, 1f).apply {
                setMargins(dp(10), 0, dp(10), 0)
            })
            addView(badge)
        }
        val top = FrameLayout(this).apply {
            // Top/bottom scrims (old player): controls stay readable
            // over any video without a hard panel edge.
            addView(View(this@PlayerActivity).apply {
                background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                    intArrayOf(Color.argb(150, 0, 0, 0), Color.TRANSPARENT))
            }, FrameLayout.LayoutParams(-1, dp(84), Gravity.TOP))
            addView(View(this@PlayerActivity).apply {
                background = GradientDrawable(GradientDrawable.Orientation.BOTTOM_TOP,
                    intArrayOf(Color.argb(150, 0, 0, 0), Color.TRANSPARENT))
            }, FrameLayout.LayoutParams(-1, dp(84), Gravity.BOTTOM))
            addView(head, FrameLayout.LayoutParams(-1, -2, Gravity.TOP).apply {
                setMargins(dp(14), dp(10), dp(72), 0)
            })
            // Dead centre like the old frames; the old 48dp right
            // margin shifted play/pause visibly left of centre.
            addView(centre, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
            addView(bottom, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM).apply {
                setMargins(dp(14), 0, dp(72), dp(12))
            })
            addView(scroll, FrameLayout.LayoutParams(-2, -1,
                Gravity.END).apply {
                setMargins(0, dp(4), dp(8), dp(4))
            })
        }
        bar = top
        // While locked this layer takes every touch; only Unlock works.
        val shield = FrameLayout(this).apply {
            isClickable = true
            visibility = View.GONE
        }
        shield.addView(Button(this).apply {
            text = "Unlock"
            setOnClickListener {
                locked = false
                refreshPipParams()
                shield.visibility = View.GONE
                showUi()
            }
        }, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))

        extra("Last channel") {
            if (last >= 0 && last < p.mediaItemCount) p.seekToDefaultPosition(last)
            else toast("আগের কোনো channel নেই")
        }
        button("Speed") {
            if (p.isCurrentMediaItemLive) toast("Live stream-এ speed বদলানো যায় না")
            else {
                val speeds = floatArrayOf(0.25f, 0.5f, 1f, 1.25f, 1.5f, 1.75f, 2f, 3f, 4f)
                val slider = android.widget.SeekBar(this).apply {
                    max = 15
                    progress = ((p.playbackParameters.speed * 4).toInt() - 1).coerceIn(0, 15)
                    setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                        override fun onProgressChanged(bar: android.widget.SeekBar, v: Int, user: Boolean) {
                            if (user) p.setPlaybackSpeed((v + 1) / 4f)
                        }
                        override fun onStartTrackingTouch(bar: android.widget.SeekBar) {}
                        override fun onStopTrackingTouch(bar: android.widget.SeekBar) {
                            toast("${(bar.progress + 1) / 4f}x")
                        }
                    })
                }
                choose("Playback speed", speeds.map { "${it}x" },
                    speeds.indexOfFirst { it == p.playbackParameters.speed }, slider) { p.setPlaybackSpeed(speeds[it]) }
            }
        }
        extra("Sleep") {
            val minutes = intArrayOf(0, 15, 30, 45, 60, 90)
            choose("Sleep timer", minutes.map { if (it == 0) "Off" else "$it minutes" }) {
                sleeper.removeCallbacks(sleep)
                if (minutes[it] > 0) sleeper.postDelayed(sleep, minutes[it] * 60_000L)
            }
        }
        extra("Night") {
            night.visibility = if (night.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        }
        extra("Repeat") {
            val on = p.repeatMode != Player.REPEAT_MODE_ONE
            p.repeatMode = if (on) Player.REPEAT_MODE_ONE
                else if (shortsMode) Player.REPEAT_MODE_ALL
                else Player.REPEAT_MODE_OFF
            toast(if (on) "Repeat on" else "Repeat off")
        }
        button("Lock") {
            locked = true
            refreshPipParams()
            sleeper.removeCallbacks(hideUiRunnable)
            top.visibility = View.GONE
            uiVisible = false
            shield.visibility = View.VISIBLE
        }
        button("Info") { info() }
        button("More") { choose("More", more.map { it.first }) { more[it].second() } }

        val root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        // Pillarbox/letterbox stays plain black (old player); any
        // blurred sides are the channel's own broadcast frame.
        view.setBackgroundColor(Color.BLACK)
        root.addView(view, FrameLayout.LayoutParams(-1, -1))
        root.addView(night)
        root.addView(top, FrameLayout.LayoutParams(-1, -1))
        val message = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(12))
        }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            visibility = View.GONE
            background = sheet()
            setPadding(dp(20), dp(16), dp(20), dp(16))
            addView(message)
            addView(LinearLayout(this@PlayerActivity).apply {
                addView(glass("Try again") {
                    fallbackGen++; failures = 0
                    errorBox?.visibility = View.GONE; p.prepare(); p.play(); showUi()
                })
                addView(glass("Next channel") {
                    fallbackGen++; failures = 0
                    errorBox?.visibility = View.GONE
                    if (p.hasNextMediaItem()) {
                        p.seekToNextMediaItem(); p.prepare(); p.play()
                    } else toast("আর কোনো source নেই")
                })
            })
        }
        errorBox = box
        errorText = message
        spinner = android.widget.ProgressBar(this).apply {
            visibility = View.GONE
            if (Build.VERSION.SDK_INT >= 21)
                indeterminateTintList =
                    android.content.res.ColorStateList.valueOf(Color.WHITE)
        }
        // Above the centre cluster, never on top of play/+10s.
        root.addView(spinner, FrameLayout.LayoutParams(dp(40), dp(40),
            Gravity.CENTER).apply { setMargins(0, 0, 0, dp(150)) })
        root.addView(box, FrameLayout.LayoutParams(dp(360), -2, Gravity.CENTER))
        // Old-player swipe indicator (gShow): centre pill with %.
        swipeLabel = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
            visibility = View.GONE
            background = sheet()
            setPadding(dp(18), dp(10), dp(18), dp(10))
        }
        root.addView(swipeLabel, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
        root.addView(shield)
        setContentView(root)
        // Single tap toggles the glass UI; double tap seeks -/+10 s
        // showing NO UI. Overlay children (rail/panel/cluster)
        // still get their own touches first.
        val gestures = android.view.GestureDetector(this,
            object : android.view.GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: android.view.MotionEvent) = true
                override fun onSingleTapConfirmed(e: android.view.MotionEvent): Boolean {
                    if (locked) return true
                    if (uiVisible) hideUi() else showUi()
                    return true
                }
                override fun onDoubleTap(e: android.view.MotionEvent): Boolean {
                    if (locked) return true
                    seekBy(if (e.x < view.width / 2f) -10_000L else 10_000L, quiet = true)
                    hideUi()
                    return true
                }
                // Old player: vertical swipe, left half brightness,
                // right half volume (index.html GZ gesture). Only a
                // clearly vertical drag engages, so taps, double-tap
                // seek and horizontal moves are untouched.
                override fun onScroll(e1: android.view.MotionEvent?,
                    e2: android.view.MotionEvent, dx: Float, dy: Float): Boolean {
                    if (locked || e1 == null) return false
                    if (swipeMode == 0) {
                        swipeAccum += dy
                        if (kotlin.math.abs(swipeAccum) < dp(24)) return false
                        swipeMode = if (e1.x < view.width / 2f) 1 else 2
                    }
                    val frac = dy / view.height.coerceAtLeast(1)
                    if (swipeMode == 1) {
                        val attrs = window.attributes
                        val cur = if (attrs.screenBrightness >= 0f)
                            attrs.screenBrightness else 0.5f
                        val next = (cur + frac).coerceIn(0.02f, 1f)
                        attrs.screenBrightness = next
                        window.attributes = attrs
                        showSwipe("Brightness ${(next * 100).roundToInt()}%")
                    } else {
                        val am = getSystemService(Context.AUDIO_SERVICE)
                            as android.media.AudioManager
                        val max = am.getStreamMaxVolume(
                            android.media.AudioManager.STREAM_MUSIC)
                        val cur = am.getStreamVolume(
                            android.media.AudioManager.STREAM_MUSIC)
                        // Per-event steps are <1 volume notch on a
                        // slow swipe; carry the fraction or volume
                        // would never move.
                        swipeVolFrac += frac * max
                        val step = swipeVolFrac.toInt()
                        swipeVolFrac -= step
                        val next = (cur + step).coerceIn(0, max)
                        if (next != cur) am.setStreamVolume(
                            android.media.AudioManager.STREAM_MUSIC, next, 0)
                        showSwipe("Volume ${if (max > 0) next * 100 / max else 0}%")
                    }
                    return true
                }
            })
        view.setOnTouchListener { _, event ->
            if (event.actionMasked == android.view.MotionEvent.ACTION_DOWN) {
                swipeMode = 0; swipeAccum = 0f; swipeVolFrac = 0f
            }
            gestures.onTouchEvent(event)
        }
        showUi()
        sleeper.post(overlayTick)
        current = startIndex
        // JAVair live-sync start offset (46): bridge startSec -> startMs.
        var pendingStartMs = startPosMs
        p.addListener(object : Player.Listener {
            // PlayerView resets the shape for every new video size.
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (ratio > 0f) applyRatio(videoSize)
                // PiP window shape follows the real video shape
                // (portrait Shorts no longer get a landscape window).
                refreshPipParams()
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                // Play/pause icon in PiP + auto-enter eligibility
                // (auto-enter only while actually playing).
                refreshPipParams()
                refreshOverlay()
                // Paused UI stays up; playing UI auto-hides in 3.5 s.
                if (isPlaying && uiVisible) scheduleHide()
                if (!isPlaying) saveRestoreState()
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_BUFFERING && wasReady) stalls++
                refreshOverlay()
                if (playbackState == Player.STATE_READY) {
                    wasReady = true
                    failures = 0
                    errorBox?.visibility = View.GONE
                    // Real duration from the player controller (46):
                    // the default controller seekbar already shows
                    // position/duration; persist JAVair code durations
                    // so the live schedule stops using the 2h estimate
                    // for entries this phone has actually played.
                    val durMs = p.duration
                    if (durMs > 0) {
                        val title = p.currentMediaItem?.mediaMetadata?.title
                            ?.toString() ?: ""
                        val code = Regex("JAVair[^·]*·\\s*([A-Za-z]{2,}-?\\d{2,})")
                            .find(title)?.groupValues?.getOrNull(1)?.uppercase()
                        if (code != null) {
                            try {
                                val all = JSONObject(
                                    prefStr(settings, "learnedDurations")
                                        ?: "{}")
                                all.put(code, durMs / 1000L)
                                // Cap growth: one entry per code forever
                                // otherwise (arbitrary oldest-out is fine,
                                // a dropped code just re-learns).
                                while (all.length() > 500) {
                                    val k = all.keys().asSequence()
                                        .firstOrNull { it != code } ?: break
                                    all.remove(k)
                                }
                                settings.edit()
                                    .putString("learnedDurations", all.toString())
                                    .apply()
                            } catch (e: Exception) { /* pref only */ }
                        }
                        // Offset past the real end (estimate was long):
                        // land near the end instead of instantly ending.
                        // Restored position past the real end (shorter
                        // cut / finished item) also lands near the
                        // end; a restored near-end position inside
                        // the duration is the user's and stays.
                        if (pendingStartMs > 0 &&
                            ((!restoredPos && pendingStartMs >= durMs - 5000L) ||
                                pendingStartMs >= durMs)) {
                            p.seekTo(maxOf(0L, durMs - 60_000L))
                        }
                        pendingStartMs = 0L
                    }
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                totalFailures++
                lastError = error.errorCodeName
                refreshOverlay()
                val http = (error.cause as? androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException)?.responseCode
                val why = when {
                    http != null -> "Server সাড়া দিয়েছে HTTP $http। লিংকটি বন্ধ বা অনুমতি নেই।"
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED -> "Stream server-এ পৌঁছানো যাচ্ছে না। Internet দেখুন।"
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT -> "Stream সময়মতো সাড়া দেয়নি।"
                    error.errorCode / 1000 == 3 -> "এই source-এর file চালানো গেল না।"
                    error.errorCode / 1000 == 4 -> "এই ফোন stream-টি decode করতে পারছে না।"
                    else -> "Stream চালানো গেল না।"
                }
                // Fallback: silently try the next source, capped so a dead
                // list cannot loop forever. Only then show the error box.
                // A parsing/container error (landing HTML or a dead file
                // shape, ERROR_CODE_PARSING_*) is never the user's
                // problem while another source exists: auto-next at
                // once, no toast, no error dialog, and no 6-failure cap
                // stranding a good source later in the queue (the queue
                // end still bounds it; Shorts wrap keeps the cap).
                // JAVair offset was for the failed first item only:
                // without this, READY of the auto-next video could
                // seek it to near its end (46 seek leak).
                pendingStartMs = 0L
                val failedAt = p.currentMediaItemIndex
                val cap = minOf(6, urls.size - 1 - failedAt + failures)
                // Shorts loops the queue (REPEAT_MODE_ALL): a failure
                // on the last reel wraps to the first instead of
                // sticking on the error box; the failures cap still
                // stops a dead queue looping forever.
                val next = when {
                    failedAt + 1 < urls.size -> failedAt + 1
                    shortsMode && urls.size > 1 -> 0
                    else -> -1
                }
                val parseError = error.errorCode / 1000 == 3
                if (next >= 0 && (failures < 6 || (parseError && !shortsMode))) {
                    failures++
                    fallbackTarget = next
                    val gen = ++fallbackGen
                    if (!parseError) {
                        toast("এই source চলল না, পরেরটা দেখছি ($failures/$cap)")
                    }
                    sleeper.postDelayed({
                        // Skip if the user already acted (moved away,
                        // moved back, tapped Try again/Next): the
                        // generation check catches move-away-and-back,
                        // which the index check alone missed.
                        if (player != null && !isDestroyed &&
                            gen == fallbackGen &&
                            p.currentMediaItemIndex == failedAt) {
                            p.seekTo(next, 0L)
                            p.prepare()
                            p.play()
                        }
                    }, if (parseError) 150L else 700L)
                    return
                }
                errorText?.text = "$why\n${error.errorCodeName}"
                errorBox?.visibility = View.VISIBLE
            }

            override fun onMediaItemTransition(item: MediaItem?, reason: Int) {
                fallbackGen++
                if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT) return
                // A manual switch (or natural auto-advance) starts a
                // fresh failure cap for the new item; only the
                // fallback's own seek keeps counting, so a dead list
                // still cannot loop. Before, 6 failures on earlier
                // sources left every later manual pick with no
                // auto-next at all.
                if (p.currentMediaItemIndex != fallbackTarget) failures = 0
                fallbackTarget = -1
                // Any real transition ends the first-item JAVair
                // offset's life (see onPlayerError).
                if (p.currentMediaItemIndex != startIndex) pendingStartMs = 0L
                subs.clear()
                errorBox?.visibility = View.GONE
                refreshOverlay()
                stalls = 0
                wasReady = false
                val now = p.currentMediaItemIndex
                if (now != current) {
                    last = current
                    current = now
                }
                if (now in urls.indices) {
                    remember(urls[now], names[now])
                    heading?.text = names[now]
                    // Mixed-source queue: this item's own page referer
                    // from here on, not the previous source's.
                    if (perItemReferer) {
                        http.setItemReferer(referers.getOrNull(now))
                    }
                }
                item?.mediaMetadata?.title?.takeIf { it.isNotEmpty() }?.let {
                    Toast.makeText(this@PlayerActivity, it, Toast.LENGTH_SHORT).show()
                }
                // A track chosen for one channel does not apply to the next.
                // No prepare() here: ExoPlayer prepares the new item itself,
                // and re-preparing restarted buffering on every transition.
                p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                    .clearOverrides()
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
                    .build()
            }
        })
        // startMs = JAVair live offset inside the first item (46);
        // ExoPlayer seeks before first frame, seekbar/duration then
        // come from the real stream, not the schedule estimate.
        p.setMediaItems(urls.mapIndexed { i, u ->
            MediaItem.Builder().setUri(u)
                .setMediaMetadata(MediaMetadata.Builder().setTitle(names[i]).build())
                .build()
        }, startIndex, startPosMs)
        p.prepare()
        p.playWhenReady = true
        registerPipReceiver()
        refreshPipParams()

        // My TV Wrapped: every 10 s of real playback is saved per day and channel.
        val uid = android.os.Process.myUid()
        var seen = android.net.TrafficStats.getUidRxBytes(uid)
        sleeper.postDelayed(object : Runnable {
            override fun run() {
                if (player == null) return
                val total = android.net.TrafficStats.getUidRxBytes(uid)
                val used = (total - seen).coerceAtLeast(0L)
                seen = total
                if (p.isPlaying) {
                    // Restore point at most ~10 s stale if the process
                    // is killed without onPause/onStop running.
                    saveRestoreState()
                    val name = p.currentMediaItem?.mediaMetadata?.title?.toString() ?: "Unknown"
                    val day = java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).format(java.util.Date())
                    val all = try {
                        org.json.JSONObject(prefStr(settings, "wrapped") ?: "{}")
                    } catch (e: org.json.JSONException) { org.json.JSONObject() }
                    val today = all.optJSONObject(day) ?: org.json.JSONObject()
                    val old = today.optJSONArray(name)
                    today.put(name, org.json.JSONArray()
                        .put((old?.optLong(0) ?: 0L) + 10L)
                        .put((old?.optLong(1) ?: 0L) + used))
                    all.put(day, today)
                    // Prune past ~90 days (yyyy-MM-dd sorts as text):
                    // the whole JSON is parsed+rewritten every 10 s.
                    val cutoff = java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US)
                        .format(java.util.Date(System.currentTimeMillis() - 90L * 24 * 60 * 60 * 1000))
                    val oldDays = all.keys().asSequence().filter { it < cutoff }.toList()
                    for (d in oldDays) all.remove(d)
                    settings.edit().putString("wrapped", all.toString()).apply()
                }
                sleeper.postDelayed(this, 10000L)
            }
        }, 10000L)
    }

    private fun dp(n: Int) = (n * resources.displayMetrics.density).toInt()

    // Line icons on a 24x24 grid. "M" starts a line, the other points continue it.
    private val icons = mapOf(
        "Quality" to "M3 7 21 7 M3 17 21 17 M9 4 9 10 M15 14 15 20",
        "Audio" to "M9 18 9 5 19 3 19 16 M9 18 6 20 4 18 6 16 9 18 M19 16 16 18 14 16 16 14 19 16",
        "Subtitle" to "M3 5 21 5 21 19 3 19 3 5 M6 15 12 15 M15 15 18 15",
        "Aspect" to "M4 9 4 4 9 4 M15 4 20 4 20 9 M20 15 20 20 15 20 M9 20 4 20 4 15",
        "Mute" to "M4 9 8 9 13 5 13 19 8 15 4 15 4 9 M16 9 21 15 M21 9 16 15",
        "Mirror" to "M12 3 12 21 M9 7 3 17 9 17 9 7 M15 7 21 17 15 17 15 7",
        "Enhance" to "M12 3 14 10 21 12 14 14 12 21 10 14 3 12 10 10 12 3",
        "PiP" to "M3 5 21 5 21 19 3 19 3 5 M12 12 18 12 18 16 12 16 12 12",
        "Last channel" to "M9 5 4 10 9 15 M4 10 15 10 20 14 20 19",
        "Speed" to "M4 18 3 13 6 8 12 6 18 8 21 13 20 18 M12 15 16 10",
        "Sleep" to "M14 3 8 5 4 11 6 18 12 21 18 19 21 14 15 15 11 11 11 7 14 3",
        "Night" to "M12 3 18 5 21 12 18 19 12 21 6 19 3 12 6 5 12 3 12 21",
        "Repeat" to "M4 11 4 7 19 7 M16 4 19 7 16 10 M20 13 20 17 5 17 M8 14 5 17 8 20",
        "Lock" to "M6 11 18 11 18 20 6 20 6 11 M8 11 8 6 10 4 14 4 16 6 16 11",
        "More" to "M5 12 6 12 M12 12 13 12 M19 12 20 12",
        "Info" to "M12 3 18 5 21 12 18 19 12 21 6 19 3 12 6 5 12 3 M12 11 12 17 M12 7 12 8",
    )

    /** Shows an icon instead of the word; the word stays for screen readers. */
    private fun icon(button: Button, label: String, padDp: Int = 13) {
        val data = icons[label] ?: return
        val path = android.graphics.Path()
        val parts = data.split(" ")
        var i = 0
        while (i < parts.size) {
            val move = parts[i].startsWith("M")
            val x = parts[i].removePrefix("M").toFloat()
            val y = parts[i + 1].toFloat()
            if (move) path.moveTo(x, y) else path.lineTo(x, y)
            i += 2
        }
        val size = dp(22)
        path.transform(android.graphics.Matrix().apply { setScale(size / 24f, size / 24f) })
        val shape = android.graphics.drawable.shapes.PathShape(path, size.toFloat(), size.toFloat())
        val drawable = android.graphics.drawable.ShapeDrawable(shape).apply {
            paint.color = Color.WHITE
            paint.style = android.graphics.Paint.Style.STROKE
            paint.strokeWidth = dp(2).toFloat()
            paint.strokeCap = android.graphics.Paint.Cap.ROUND
            paint.strokeJoin = android.graphics.Paint.Join.ROUND
            paint.isAntiAlias = true
            intrinsicWidth = size
            intrinsicHeight = size
            setBounds(0, 0, size, size)
        }
        button.text = ""
        button.contentDescription = label
        button.setCompoundDrawables(drawable, null, null, null)
        button.setPadding(dp(padDp), 0, dp(padDp), 0)
        if (Build.VERSION.SDK_INT >= 26) button.tooltipText = label
    }

    /** Translucent pill with a bright rim, matching the app's glass look. */
    private fun glass(label: String, action: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setTextColor(Color.WHITE)
        minWidth = dp(42)
        minimumWidth = dp(42)
        minHeight = dp(40)
        minimumHeight = dp(40)
        setPadding(dp(14), 0, dp(14), 0)
        background = GradientDrawable().apply {
            cornerRadius = dp(24).toFloat()
            setColor(Color.argb(64, 20, 20, 24))
            setStroke(dp(1), Color.argb(110, 255, 255, 255))
        }
        setOnClickListener { action() }
    }

    /** Glass circle: translucent fill, bright white rim (old player). */
    private fun glassCircle(label: String, sizeDp: Int, textSp: Float,
                            action: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        textSize = textSp
        setTextColor(Color.WHITE)
        setShadowLayer(4f, 0f, 1f, Color.BLACK)
        minWidth = 0
        minimumWidth = 0
        minHeight = 0
        minimumHeight = 0
        setPadding(0, 0, 0, 0)
        background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setSize(dp(sizeDp), dp(sizeDp))
            // Translucent dark glass (old frames): video shows
            // through the circle, bright rim keeps it readable
            // over bright scenes. 150 alpha read as solid black.
            setColor(Color.argb(115, 12, 12, 18))
            setStroke(dp(1), Color.argb(150, 255, 255, 255))
        }
        setOnClickListener { action() }
    }

    private fun showUi() {
        if (locked) return
        bar?.visibility = View.VISIBLE
        uiVisible = true
        refreshOverlay()
        scheduleHide()
    }

    private fun hideUi() {
        sleeper.removeCallbacks(hideUiRunnable)
        bar?.visibility = View.GONE
        uiVisible = false
    }

    /** Auto-hide after 3.5 s, only while actually playing. */
    private fun scheduleHide() {
        sleeper.removeCallbacks(hideUiRunnable)
        if (player?.isPlaying == true && !locked)
            sleeper.postDelayed(hideUiRunnable, 3500L)
    }

    private fun togglePlay() {
        val p = player ?: return
        if (p.playbackState == Player.STATE_ENDED) {
            // Replay from the start only if still at the end; a
            // -10s seek back from the credits keeps its position.
            if (p.duration <= 0L || p.currentPosition >= p.duration - 1000L)
                p.seekTo(0L)
            p.play()
        } else if (p.playWhenReady) p.pause() else p.play()
        refreshOverlay()
        // Pausing keeps the UI up; resuming restarts the 3.5 s hide.
        if (p.playWhenReady) scheduleHide()
        else sleeper.removeCallbacks(hideUiRunnable)
    }

    /** +/-10 s, clamped before the exact end (seeking to duration
     *  ended the item and auto-advanced instead of landing near
     *  the end). Live without a DVR window cannot seek. */
    private fun seekBy(delta: Long, quiet: Boolean = false) {
        val p = player ?: return
        if (p.isCurrentMediaItemLive && p.duration <= 0L) {
            // Double-tap seek shows no UI at all, not even a toast.
            if (!quiet) toast("Live stream-এ seek করা যায় না")
            return
        }
        val target = (p.currentPosition + delta).coerceAtLeast(0L)
        p.seekTo(if (p.duration > 1000L) minOf(target, p.duration - 1000L) else target)
        refreshOverlay()
    }

    private fun fmtTime(ms: Long): String {
        val total = (ms.coerceAtLeast(0L) / 1000L).toInt()
        val h = total / 3600
        val m = (total % 3600) / 60
        val sec = total % 60
        return if (h > 0) String.format(java.util.Locale.US, "%d:%02d:%02d", h, m, sec)
            else String.format(java.util.Locale.US, "%d:%02d", m, sec)
    }

    /** Keeps centre cluster, bottom panel and spinner truthful. */
    private fun refreshOverlay() {
        val p = player ?: return
        // playWhenReady, not isPlaying: buffering-to-play still
        // shows pause, and tapping it really pauses.
        playButton?.text =
            if (p.playWhenReady && p.playbackState != Player.STATE_ENDED) "❚❚" else "▶"
        val queue = p.mediaItemCount > 1
        prevButton?.visibility = if (queue) View.VISIBLE else View.GONE
        nextButton?.visibility = if (queue) View.VISIBLE else View.GONE
        prevButton?.alpha = if (p.hasPreviousMediaItem()) 1f else 0.35f
        nextButton?.alpha = if (p.hasNextMediaItem()) 1f else 0.35f
        val buffering = p.playbackState == Player.STATE_BUFFERING
        spinner?.visibility = if (buffering) View.VISIBLE else View.GONE
        centreCluster?.alpha = if (buffering) 0.45f else 1f
        val live = p.isCurrentMediaItemLive
        liveBadge?.visibility = if (live) View.VISIBLE else View.GONE
        // Old live player has no -10/+10 (nothing to seek in a
        // live edge); VOD keeps them. DVR live (duration>0) too.
        val seekable = !live || p.duration > 0L
        seekBackButton?.visibility = if (seekable) View.VISIBLE else View.GONE
        seekFwdButton?.visibility = if (seekable) View.VISIBLE else View.GONE
        seekBar?.visibility = if (p.duration > 0L) View.VISIBLE else View.GONE
        val dur = p.duration
        seekBar?.isEnabled = dur > 0L
        if (!scrubbing) {
            seekBar?.progress =
                if (dur > 0L) (p.currentPosition.coerceIn(0L, dur) * 1000L / dur).toInt()
                else 0
            timeLabel?.text = when {
                dur > 0L -> "${fmtTime(p.currentPosition)} / ${fmtTime(dur)}"
                // Badge already says LIVE at the right edge; the
                // old frame shows just the elapsed time here.
                live -> fmtTime(p.currentPosition)
                else -> "${fmtTime(p.currentPosition)} / --:--"
            }
        }
    }

    private fun applyRatio(size: VideoSize) {
        val frame = playerView?.findViewById<AspectRatioFrameLayout>(androidx.media3.ui.R.id.exo_content_frame) ?: return
        // Rotated (portrait phone) video: width/height are the coded
        // size, the displayed shape swaps them at 90/270 degrees.
        val rotated = size.unappliedRotationDegrees == 90 ||
            size.unappliedRotationDegrees == 270
        val own = if (size.width > 0 && size.height > 0) {
            if (rotated) size.height * size.pixelWidthHeightRatio / size.width
            else size.width * size.pixelWidthHeightRatio / size.height
        } else 0f
        // NaN own (bad pixel ratio) must not reach the frame layout.
        frame.setAspectRatio(if (ratio > 0f) ratio else if (own.isFinite()) own else 0f)
    }

    private fun enhance(level: Int) {
        val surface = playerView?.videoSurfaceView as? TextureView
        if (surface == null) { toast("এই stream-এ enhance চলবে না"); return }
        if (level == 0) {
            surface.setLayerPaint(null)
        } else {
            val contrast = 1f + 0.06f * level
            val shift = 128f * (1f - contrast)
            val matrix = ColorMatrix().apply { setSaturation(1f + 0.12f * level) }
            matrix.postConcat(ColorMatrix(floatArrayOf(
                contrast, 0f, 0f, 0f, shift,
                0f, contrast, 0f, 0f, shift,
                0f, 0f, contrast, 0f, shift,
                0f, 0f, 0f, 1f, 0f)))
            surface.setLayerPaint(Paint().apply { colorFilter = ColorMatrixColorFilter(matrix) })
        }
        surface.invalidate()
    }

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_SHORT).show()

    private fun showSwipe(text: String) {
        swipeLabel?.text = text
        swipeLabel?.visibility = View.VISIBLE
        sleeper.removeCallbacks(hideSwipe)
        sleeper.postDelayed(hideSwipe, 700L)
    }

    private fun sheet() = GradientDrawable().apply {
        cornerRadius = dp(22).toFloat()
        // Old menu frame is frosted/translucent, not near-solid.
        setColor(Color.argb(150, 18, 18, 22))
        setStroke(dp(1), Color.argb(90, 255, 255, 255))
    }

    private fun label(value: String, size: Float) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
        setPadding(dp(4), dp(3), dp(4), dp(6))
    }

    /** Glass panel on the right side, like the old player. */
    private fun side(title: String, fill: (android.widget.LinearLayout, android.app.Dialog) -> Unit): android.app.Dialog {
        try { panel?.dismiss() } catch (e: Exception) { }
        val dialog = android.app.Dialog(this)
        dialog.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)
        val list = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
            addView(label(title, 15f))
        }
        fill(list, dialog)
        dialog.setContentView(android.widget.ScrollView(this).apply { addView(list) })
        dialog.window?.apply {
            setBackgroundDrawable(sheet())
            clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
            attributes = attributes.apply { gravity = Gravity.END or Gravity.CENTER_VERTICAL; x = dp(12) }
        }
        dialog.setCanceledOnTouchOutside(true)
        // Async callers (subtitle search) can land after Back was
        // pressed: showing on a finishing activity throws
        // BadTokenException. Hand back the unshown dialog instead.
        if (isFinishing || isDestroyed) return dialog
        try { dialog.show() } catch (e: Exception) { return dialog }
        dialog.window?.setLayout(dp(290), -2)
        dialog.window?.decorView?.systemUiVisibility = window.decorView.systemUiVisibility
        dialog.window?.clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
        panel = dialog
        return dialog
    }

    private fun choose(title: String, labels: List<String>, selected: Int = -1,
                       header: View? = null, searchable: Boolean = false,
                       picked: (Int) -> Unit) {
        side(title) { list, dialog ->
            header?.let { list.addView(it) }
            val rows = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
            }
            fun fill(filter: String) {
                rows.removeAllViews()
                labels.forEachIndexed { i, value ->
                    if (filter.isNotEmpty() &&
                        !value.contains(filter, ignoreCase = true)) return@forEachIndexed
                    rows.addView(glass(if (i == selected) "✓  $value" else value) {
                        dialog.dismiss(); showUi(); picked(i)
                    }, LinearLayout.LayoutParams(-1, -2).apply {
                        setMargins(0, dp(3), 0, dp(3))
                    })
                }
                if (rows.childCount == 0) rows.addView(label("No match", 13f))
            }
            // Long Audio/Subtitle language lists get a search header;
            // filtering keeps the original row indices, so the
            // picked track is the one the user actually tapped.
            if (searchable && labels.size > 7) {
                list.addView(android.widget.EditText(this).apply {
                    hint = "Search language / track"
                    setSingleLine()
                    setTextColor(Color.WHITE)
                    setHintTextColor(Color.argb(160, 255, 255, 255))
                    addTextChangedListener(object : android.text.TextWatcher {
                        override fun beforeTextChanged(c: CharSequence?, a: Int, b: Int, d: Int) {}
                        override fun onTextChanged(c: CharSequence?, a: Int, b: Int, d: Int) {
                            fill(c?.toString()?.trim() ?: "")
                        }
                        override fun afterTextChanged(c: android.text.Editable?) {}
                    })
                }, LinearLayout.LayoutParams(-1, -2).apply {
                    setMargins(0, 0, 0, dp(6))
                })
            }
            list.addView(rows)
            fill("")
        }
    }

    private fun info() {
        val p = player ?: return
        val body = label("", 13f)
        val meter = android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal)
        val dialog = side("Stream health") { list, _ -> list.addView(meter); list.addView(body) }
        val tick = object : Runnable {
            override fun run() {
                if (!dialog.isShowing || isDestroyed) return
                try { tickBody() } catch (e: Exception) { }
            }
            private fun tickBody() {
                val v = p.videoFormat
                val a = p.audioFormat
                val buffer = p.totalBufferedDuration / 1000
                val speed = androidx.media3.exoplayer.upstream.DefaultBandwidthMeter.getSingletonInstance(this@PlayerActivity).bitrateEstimate
                val dropped = p.videoDecoderCounters?.droppedBufferCount ?: 0
                var score = 100 - minOf(30, stalls * 10) - minOf(20, dropped / 10)
                score -= if (buffer < 2) 30 else if (buffer < 5) 10 else 0
                if (v != null && v.bitrate > 0 && speed < v.bitrate * 1.2) score -= 20
                score = score.coerceIn(0, 100)
                meter.progress = score
                val none = "Not reported"
                body.text = listOf(
                    (if (score >= 85) "Excellent" else if (score >= 65) "Good" else "Weak") + "  $score/100 (estimate)",
                    "Buffer ahead: $buffer s",
                    "Stopped to buffer: $stalls",
                    "Dropped frames: $dropped",
                    "Network estimate: ${speed / 1000} kbps",
                    "Video size: " + if (v != null && v.width > 0) "${v.width}×${v.height}" else none,
                    "Frame rate: " + if (v != null && v.frameRate > 0) "${v.frameRate} fps" else none,
                    "Bitrate: " + if (v != null && v.bitrate > 0) "${v.bitrate / 1000} kbps" else none,
                    "Video codec: " + (v?.codecs ?: none),
                    "Audio codec: " + (a?.codecs ?: none),
                    "",
                    "Engine log",
                    "State: " + when (p.playbackState) {
                        Player.STATE_BUFFERING -> "Buffering"
                        Player.STATE_READY -> if (p.isPlaying) "Playing" else "Paused"
                        Player.STATE_ENDED -> "Ended"
                        else -> "Idle"
                    } + if (p.isCurrentMediaItemLive) " · LIVE" else "",
                    "Position: " + fmtTime(p.currentPosition) +
                        if (p.duration > 0) " / " + fmtTime(p.duration) else "",
                    "Speed: ${p.playbackParameters.speed}x",
                    "Source: ${p.currentMediaItemIndex + 1}/${p.mediaItemCount}",
                    "Stalls this source: $stalls",
                    "Source failures (all): $totalFailures",
                    "Last error: " + lastError.ifEmpty { "none" }).joinToString("\n")
                body.postDelayed(this, 1000)
            }
        }
        body.post(tick)
    }

    private fun zoom(x: Float, y: Float) {
        val surface = playerView?.videoSurfaceView ?: return
        surface.scaleX = if (surface.scaleX < 0) -x else x
        surface.scaleY = y
    }

    /** Looks at one frame and scales away black bars that are part of the picture. */
    private fun cutBorders() {
        val frame = try {
            (playerView?.videoSurfaceView as? TextureView)?.getBitmap(160, 90)
        } catch (e: Exception) { null } ?: return
        // Some OEMs hand back a differently-sized bitmap: getPixel
        // outside it throws instead of just skipping the crop.
        if (frame.width < 160 || frame.height < 90) { frame.recycle(); return }
        fun dark(c: Int) = Color.red(c) + Color.green(c) + Color.blue(c) < 48
        var x = 0; var y = 0
        try {
            while (x < 40 && (0 until 90).all { dark(frame.getPixel(x, it)) && dark(frame.getPixel(159 - x, it)) }) x++
            while (y < 22 && (0 until 160).all { dark(frame.getPixel(it, y)) && dark(frame.getPixel(it, 89 - y)) }) y++
        } catch (e: Exception) { frame.recycle(); return }
        frame.recycle()
        // A fully dark frame says nothing about borders.
        if (x >= 40 || y >= 22) return
        zoom(160f / (160 - 2 * x), 90f / (90 - 2 * y))
    }

    override fun onActivityResult(request: Int, result: Int, data: Intent?) {
        super.onActivityResult(request, result, data)
        if (request != 41) return
        // Only resume if it was playing before the picker: a paused
        // video must not start itself after cancelling the picker.
        if (resumeAfterPick) player?.play()
        resumeAfterPick = false
        val uri = data?.data ?: return
        if (result != RESULT_OK) return
        // Read off the main thread: a slow provider / 4 MB file
        // froze the player (ANR) while the stream kept playing.
        background({
            val bytes = (contentResolver.openInputStream(uri)
                ?: throw java.io.IOException("no stream")).use { readLimited(it) }
            decodeSubs(bytes)
        }) { subs.load(it) }
    }

    private fun searchSubs() {
        val input = android.widget.EditText(this).apply {
            setSingleLine()
            setTextColor(Color.WHITE)
            setText((heading?.text ?: "").toString().replace(Regex("\\(.*?\\)|\\[.*?]"), "").trim())
        }
        val dialog = android.app.AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle("Movie / series name").setView(input)
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Search") { _, _ -> pickLanguage(input.text.toString().trim()) }
        if (isFinishing || isDestroyed) return
        try { dialog.show() } catch (e: Exception) { /* finishing race */ }
    }

    private fun pickLanguage(rawQuery: String) {
        val query = rawQuery.take(200)
        if (query.isEmpty()) return
        val codes = listOf("en", "bn", "ja", "hi", "ar")
        choose("Language", listOf("English", "Bangla", "Japanese", "Hindi", "Arabic")) { n ->
            toast("Searching…")
            background({ SubSearch.find(query, codes[n]) }) { found ->
                if (found.isEmpty()) toast("কোনো subtitle পাওয়া যায়নি")
                else choose("${found.size} results", found.map { it.title }) { i ->
                    toast("Downloading…")
                    background({ SubSearch.download(found[i]) }) { subs.load(it) }
                }
            }
        }
    }

    private fun <T> background(work: () -> T, done: (T) -> Unit) {
        kotlin.concurrent.thread {
            try {
                val value = work()
                runOnUiThread {
                    if (!isDestroyed && !isFinishing) try { done(value) }
                    catch (e: Exception) { toast("হলো না") }
                }
            } catch (e: Exception) {
                runOnUiThread { if (!isDestroyed && !isFinishing) toast("হলো না: ${e.message}") }
            }
        }
    }

    /** Keeps "Recently watched" right when the channel is changed inside the player. */
    private fun remember(url: String, name: String) {
        val prefs = getSharedPreferences("onair", Context.MODE_PRIVATE)
        // Gate OFF: never write recognisable adult playback into Home Recent.
        if (prefStr(prefs, "adult18") != "1" &&
            Regex("(?i)JAVair|MissAV|JavGG|Javtiful|SupJav|JavSeen|JavHD|BestJavPorn|123av|nJAV|Fullporn|xMovies|PissVids|AnalVids|\\b[A-Z]{2,6}-\\d{3,4}\\b")
                .containsMatchIn("$name $url")) return
        val old = try {
            JSONArray(prefStr(prefs, "recent") ?: "[]")
        } catch (e: org.json.JSONException) {
            JSONArray()
        }
        var item = JSONObject().put("n", name).put("u", url).put("g", "").put("c", "").put("l", "")
        val rest = mutableListOf<JSONObject>()
        for (i in 0 until old.length()) {
            val o = old.optJSONObject(i) ?: continue
            if (o.optString("u") == url) item = o else rest.add(o)
        }
        prefs.edit().putString("recent", JSONArray(listOf(item) + rest.take(19)).toString()).apply()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() = handleBack()

    private fun handleBack() {
        if (locked) toast("আগে Unlock করুন") else finish()
    }

    /** Lists only the tracks this stream really has. */
    private fun pick(type: Int, title: String, first: String,
                     onPicked: (() -> Unit)? = null) {
        val p = player ?: return
        val atIndex = p.currentMediaItemIndex
        val labels = mutableListOf(first)
        val choices = mutableListOf<TrackSelectionOverride>()
        val playing = mutableListOf<Boolean>()
        // One row per height; the highest-bitrate variant of that height
        // wins (track order is not bitrate order, so compare explicitly).
        // height+width: same-height different-width variants (e.g.
        // 1920x1080 vs 1440x1080) are different qualities; height
        // alone made one of them unreachable.
        val bestAtHeight = mutableMapOf<Long, Int>() // size -> row index
        for (group in p.currentTracks.groups) {
            if (group.type != type) continue
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                val f = group.getTrackFormat(i)
                val label =
                    if (type == C.TRACK_TYPE_VIDEO && f.height > 0)
                        "${f.height}p" + if (f.bitrate > 0) " · ${f.bitrate / 1000} kbps" else ""
                    else (f.label ?: f.language ?: "Track ${choices.size + 1}") +
                        if (type == C.TRACK_TYPE_AUDIO && f.bitrate > 0)
                            " · ${f.bitrate / 1000} kbps" else ""
                val sizeKey = if (type == C.TRACK_TYPE_VIDEO && f.height > 0)
                    (f.height.toLong() shl 32) or (f.width.toLong() and 0xffffffffL)
                    else null
                val row = if (sizeKey != null) bestAtHeight[sizeKey] else null
                if (row == null) {
                    if (sizeKey != null) bestAtHeight[sizeKey] = choices.size
                    labels.add(label)
                    choices.add(TrackSelectionOverride(group.mediaTrackGroup, i))
                    playing.add(group.isTrackSelected(i))
                } else {
                    val kept = choices[row]
                    val keptFormat = p.currentTracks.groups
                        .firstOrNull { it.mediaTrackGroup == kept.mediaTrackGroup }
                        ?.getTrackFormat(kept.trackIndices.first())
                    if (f.bitrate > (keptFormat?.bitrate ?: 0)) {
                        labels[row + 1] = label
                        choices[row] = TrackSelectionOverride(group.mediaTrackGroup, i)
                        playing[row] = group.isTrackSelected(i)
                    } else if (group.isTrackSelected(i)) {
                        playing[row] = true
                    }
                }
            }
        }
        // Duplicate labels (two "English" subtitle/audio tracks)
        // were indistinguishable rows; number the repeats.
        val seenLabels = mutableSetOf<String>()
        for (i in 1 until labels.size) {
            if (!seenLabels.add(labels[i])) labels[i] = "${labels[i]} · ${i + 1}"
        }
        val current = p.trackSelectionParameters.overrides.values
        var selected = choices.indexOfFirst { it in current } + 1
        // No override: Auto for video/audio; for subtitles mark the track
        // that is really playing, or Off when none is. An override
        // whose track was deduped away also marks the playing row
        // instead of falsely showing Auto.
        if (selected == 0 && (type == C.TRACK_TYPE_TEXT || current.isNotEmpty()))
            selected = playing.indexOfFirst { it } + 1
        // Old app Quality sheet lists every standard height; ones
        // this stream does not offer stay visible as "not available"
        // (tapping only explains), plus a single-variant note.
        val display = mutableListOf<String>()
        val rowOf = mutableListOf<Int>() // display row -> labels index, -1 unavailable
        if (type == C.TRACK_TYPE_VIDEO) {
            display.add(labels[0]); rowOf.add(0)
            val have = labels.drop(1).mapNotNull {
                it.substringBefore('p').toIntOrNull() }.toSet()
            for (h in listOf(2160, 1440, 1080, 720, 576, 480, 360, 240, 144)) {
                val idx = labels.indexOfFirst {
                    it.substringBefore('p').toIntOrNull() == h }
                val name = when (h) {
                    2160 -> "2160p 4K"; 1440 -> "1440p QHD"
                    1080 -> "1080p Full HD"; 720 -> "720p HD"
                    else -> "${h}p"
                }
                if (idx > 0) { display.add(name); rowOf.add(idx) }
                else if (h !in have) {
                    display.add("$name not available"); rowOf.add(-1)
                }
            }
            // Non-standard heights the stream really has stay listed.
            labels.forEachIndexed { i, l ->
                if (i > 0 && i !in rowOf) { display.add(l); rowOf.add(i) }
            }
            if (choices.size <= 1)
                display.add("This stream offers a single variant.")
                    .also { rowOf.add(-1) }
        } else {
            display.addAll(labels); rowOf.addAll(labels.indices)
        }
        val displaySelected = rowOf.indexOf(selected)
        choose(title, display, displaySelected, null,
            searchable = type != C.TRACK_TYPE_VIDEO) { dn ->
            val n = rowOf.getOrElse(dn) { -1 }
            if (n < 0) { toast("Not available in this stream"); return@choose }
            // Sheet left open across an auto-next/manual switch:
            // the captured track groups belong to the old item;
            // applying them would clear/override the new item.
            if (p.currentMediaItemIndex != atIndex) {
                toast("Source বদলে গেছে, আবার বাছুন")
                return@choose
            }
            onPicked?.invoke()
            val b = p.trackSelectionParameters.buildUpon()
                .clearOverridesOfType(type)
                .setTrackTypeDisabled(type, type == C.TRACK_TYPE_TEXT && n == 0)
            if (n > 0) b.setOverrideForType(choices[n - 1])
            // Track switch only: no seek/prepare, so position is preserved.
            p.trackSelectionParameters = b.build()
        }
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(inPip, config)
        // Default controller stays off in and out of PiP; the
        // glass overlay hides in the PiP window and returns after.
        playerView?.useController = false
        if (inPip || locked) {
            bar?.visibility = View.GONE
            uiVisible = false
        } else showUi()
    }

    @Suppress("DEPRECATION")
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        // Lay out under the status bar and camera hole so Stretch fills the whole screen.
        if (Build.VERSION.SDK_INT >= 30) window.setDecorFitsSystemWindows(false)
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_FULLSCREEN or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE
    }

    private fun pipPrefOn() = prefStr(
        getSharedPreferences("onair", Context.MODE_PRIVATE), "pip") != "0"

    /**
     * PiP params (API 26+; callers guard): aspect ratio from the real
     * video size clamped to Android's 1:2.39..2.39:1 bounds, one
     * play/pause RemoteAction, and auto-enter (API 31+) only when the
     * pip pref is on, playback is running and the screen is not locked
     * -- the same conditions onUserLeaveHint always required.
     */
    private fun pipParams(): PictureInPictureParams {
        val b = PictureInPictureParams.Builder()
        val vs = player?.videoSize
        if (vs != null && vs.width > 0 && vs.height > 0) {
            val rotated = vs.unappliedRotationDegrees == 90 ||
                vs.unappliedRotationDegrees == 270
            // pixelWidthHeightRatio can be NaN/0 from a broken stream:
            // coerceIn keeps NaN and roundToInt() then throws.
            val rawRatio = if (rotated)
                vs.height * vs.pixelWidthHeightRatio / vs.width
            else vs.width * vs.pixelWidthHeightRatio / vs.height
            val ratio = (if (rawRatio.isFinite() && rawRatio > 0f) rawRatio else 16f / 9f)
                .coerceIn(1f / 2.39f, 2.39f)
            val rational = if (ratio >= 1f)
                Rational((ratio * 100).roundToInt().coerceIn(100, 239), 100)
            else
                Rational(100, (100f / ratio).roundToInt().coerceIn(100, 239))
            try { b.setAspectRatio(rational) } catch (e: Exception) { }
        }
        try {
            val playing = player?.isPlaying == true
            val pi = PendingIntent.getBroadcast(
                this, 7411,
                Intent(PIP_TOGGLE).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            b.setActions(listOf(RemoteAction(
                Icon.createWithResource(this,
                    if (playing) android.R.drawable.ic_media_pause
                    else android.R.drawable.ic_media_play),
                if (playing) "Pause" else "Play",
                if (playing) "Pause" else "Play", pi)))
        } catch (e: Exception) { /* action is a bonus; PiP itself must still open */ }
        if (Build.VERSION.SDK_INT >= 31) {
            try {
                b.setAutoEnterEnabled(pipPrefOn() && player?.isPlaying == true && !locked)
            } catch (e: Exception) { }
        }
        return b.build()
    }

    /** Re-arm PiP params (aspect/icon/auto-enter) after state changes. */
    private fun refreshPipParams() {
        if (Build.VERSION.SDK_INT < 26 || isDestroyed) return
        try { setPictureInPictureParams(pipParams()) } catch (e: Exception) { }
    }

    private fun registerPipReceiver() {
        if (Build.VERSION.SDK_INT < 26 || pipReceiver != null) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                val p = player ?: return
                if (p.isPlaying) p.pause() else p.play()
                refreshPipParams()
                saveRestoreState()
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= 33)
                registerReceiver(r, IntentFilter(PIP_TOGGLE), Context.RECEIVER_NOT_EXPORTED)
            else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(r, IntentFilter(PIP_TOGGLE))
            }
            pipReceiver = r
        } catch (e: Exception) { /* PiP action just will not toggle */ }
    }

    /**
     * Persist queue index+position for process-death restore. Live
     * items keep only the index (position -1 = none): a stale live
     * offset is worse than the intent's live-sync startMs, which the
     * restore path then keeps. Ended items restart their own index
     * from 0 rather than at the credits.
     */
    private fun saveRestoreState() {
        val p = player ?: return
        if (queueKey.isEmpty()) return
        try {
            val pos = when {
                p.isCurrentMediaItemLive -> -1L
                p.playbackState == Player.STATE_ENDED -> 0L
                else -> p.currentPosition.coerceAtLeast(0L)
            }
            getSharedPreferences("onair", Context.MODE_PRIVATE).edit()
                .putString("playerRestoreKey", queueKey)
                .putInt("playerRestoreIndex", p.currentMediaItemIndex)
                .putLong("playerRestorePosMs", pos)
                .apply()
        } catch (e: Exception) { /* restore point only */ }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        val p = player ?: return
        outState.putInt("restoreIndex", p.currentMediaItemIndex)
        // Live: no position key, so restore keeps the intent's
        // live-sync startMs instead of a stale offset.
        if (!p.isCurrentMediaItemLive) {
            outState.putLong("restorePosMs",
                if (p.playbackState == Player.STATE_ENDED) 0L
                else p.currentPosition.coerceAtLeast(0L))
        }
        saveRestoreState()
    }

    override fun onPause() {
        saveRestoreState()
        super.onPause()
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Fallback for API < 31 (no auto-enter) and phones that refuse
        // auto-enter: same conditions as before.
        if (pipPrefOn() && Build.VERSION.SDK_INT >= 26 &&
            player?.isPlaying == true && !locked) {
            try {
                enterPictureInPictureMode(pipParams())
            } catch (e: Exception) { /* phone refused PiP; background rule below */ }
        }
    }

    override fun onStop() {
        saveRestoreState()
        super.onStop()
        // Keep playing in PiP, or when background play is on (Home/screen off).
        val keep = prefStr(getSharedPreferences("onair", Context.MODE_PRIVATE),
            "background") == "1"
        val inPip = Build.VERSION.SDK_INT >= 26 && isInPictureInPictureMode
        if (!keep && !inPip) player?.pause()
    }

    override fun onDestroy() {
        // ExternalSubs tick re-posts itself every 200 ms forever if
        // not cleared; the wrapped-stats and fallback runnables ride
        // the same handler. Panel dialog would leak its window.
        // Each step guarded: one throw skipped the rest + super.
        try { subs.clear() } catch (e: Exception) { }
        pipReceiver?.let { try { unregisterReceiver(it) } catch (e: Exception) { } }
        pipReceiver = null
        try { panel?.dismiss() } catch (e: Exception) { }
        panel = null
        try { sleeper.removeCallbacksAndMessages(null) } catch (e: Exception) { }
        try { booster?.release() } catch (e: Exception) { }
        booster = null
        try { playerView?.player = null } catch (e: Exception) { }
        try { player?.release() } catch (e: Exception) { }
        player = null
        super.onDestroy()
    }

    companion object {
        private const val PIP_TOGGLE = "com.onair.tv.PIP_PLAY_PAUSE"
    }
}

/**
 * Header-scoping HTTP factory for the player and inline reels.
 *
 * Why: DefaultHttpDataSource default properties are sent with EVERY
 * request the player makes — every queue item on auto-next, every
 * HLS segment/key host. A Cookie/Authorization meant for the chosen
 * source therefore leaked to the next source's host (round-6 #58).
 *
 * Rules, applied per request (DataSpec URI) in [filter]:
 * - Credential headers (Cookie, Authorization, api-key/token
 *   family) go only to a scope host (the chosen stream host or the
 *   referer/page host, or a subdomain of either) and only over
 *   https — never cleartext, never to a different source on
 *   auto-next. Same-host playback (e.g. a javhdz page + stream)
 *   keeps its Referer and credentials.
 * - Referer/Origin are not credentials: referer-gated CDNs check
 *   the page URL on a different stream host, so they stay for the
 *   intended queue. On an https page -> http stream downgrade the
 *   referer is reduced to its origin and Origin is dropped, so the
 *   exact page path never travels in cleartext.
 * - Hop-by-hop/framing headers (Host, Content-Length, Range, ...)
 *   and CRLF-smuggled names/values are dropped outright.
 * - A per-item referer (bridge `referers`) replaces the queue
 *   referer on media-item transition via [setItemReferer], so a
 *   mixed-source queue does not carry site A's page to site B.
 *   ExoPlayer may preload the next item before the transition
 *   callback; that preload can still see the previous referer —
 *   credentials are host-scoped regardless, so only the page URL
 *   is exposed in that window.
 * - Redirect hops inside DefaultHttpDataSource are not visible
 *   here: if a scope host redirects cross-host, the delegate may
 *   re-send the filtered headers to the redirect target. Closing
 *   that needs a hand-rolled HttpDataSource; not done surgically
 *   (playback semantics risk, no Kotlin compile on this box).
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class ScopedHttpDataSourceFactory(
    userAgent: String,
    baseHeaders: Map<String, String>,
    credentialHosts: Set<String>,
) : DataSource.Factory {
    private val agent: String
    private val base: Map<String, String>
    @Volatile private var itemReferer: String? = null
    private val scopeHosts: Set<String>

    init {
        val clean = LinkedHashMap<String, String>()
        var ua = cleanHeaderValue(userAgent)
        for ((k, v) in baseHeaders) {
            val name = k.trim()
            val value = cleanHeaderValue(v)
            if (!isHeaderName(name) || value.isEmpty()) continue
            if (name.equals("User-Agent", true)) {
                // Per-play UA (e.g. YouTube Worker headers) wins over
                // the settings/default agent, like per-play referer.
                ua = value
                continue
            }
            if (name.equals("Referer", true) && cleanReferer(value) == null) continue
            clean[name] = value
        }
        agent = ua.ifEmpty {
            "Mozilla/5.0 (Linux; Android 13) Chrome/120 Mobile Safari/537.36"
        }
        base = clean
        scopeHosts = credentialHosts.mapNotNull { it.lowercase().ifEmpty { null } }.toSet()
    }

    /**
     * Switch the page referer to a queue item. Credential scope is
     * NOT widened to the new item's host: the single Cookie/
     * Authorization in base headers belongs to the chosen source,
     * so auto-next to a different host must strip it, not adopt it.
     */
    fun setItemReferer(referer: String?) {
        itemReferer = cleanReferer(referer)
    }

    override fun createDataSource(): DataSource = ScopedDataSource()

    private fun inScope(host: String?): Boolean {
        if (host.isNullOrEmpty()) return false
        val h = host.lowercase()
        return scopeHosts.any { h == it || h.endsWith(".$it") }
    }

    /** Headers allowed to travel to [uri], from [headers]. */
    private fun filter(uri: Uri, headers: Map<String, String>): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        val https = uri.scheme.equals("https", true)
        for ((k, v) in headers) {
            val name = k.trim()
            val value = cleanHeaderValue(v)
            if (!isHeaderName(name) || value.isEmpty()) continue
            val lower = name.lowercase()
            if (lower in BLOCKED) continue
            if (isCredential(lower)) {
                if (!https || !inScope(uri.host)) continue
                out[name] = value
                continue
            }
            if (lower == "referer") {
                val ref = cleanReferer(value) ?: continue
                out[name] = if (!https && ref.startsWith("https://", true)) {
                    originOf(ref) ?: continue
                } else ref
                continue
            }
            if (lower == "origin" && !https &&
                value.startsWith("https://", true)) continue
            out[name] = value
        }
        return out
    }

    private inner class ScopedDataSource : DataSource {
        private val listeners = mutableListOf<TransferListener>()
        private var delegate: DataSource? = null

        override fun addTransferListener(transferListener: TransferListener) {
            listeners.add(transferListener)
            delegate?.addTransferListener(transferListener)
        }

        override fun open(dataSpec: DataSpec): Long {
            val merged = LinkedHashMap(base)
            itemReferer?.let { ref ->
                merged.keys.filter { it.equals("Referer", true) }
                    .forEach { merged.remove(it) }
                merged["Referer"] = ref
            }
            val d = DefaultHttpDataSource.Factory()
                .setUserAgent(agent)
                .setAllowCrossProtocolRedirects(true)
                .setDefaultRequestProperties(filter(dataSpec.uri, merged))
                .createDataSource()
            listeners.forEach { d.addTransferListener(it) }
            delegate = d
            // DataSpec headers (media-source supplied) get the same
            // scoping; they would otherwise bypass the filter.
            val specHeaders = filter(dataSpec.uri, dataSpec.httpRequestHeaders)
            val spec = if (specHeaders == dataSpec.httpRequestHeaders) dataSpec
                else dataSpec.withRequestHeaders(specHeaders)
            return d.open(spec)
        }

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
            delegate?.read(buffer, offset, length)
                ?: throw java.io.IOException("DataSource not open")

        override fun getUri(): Uri? = delegate?.uri

        override fun getResponseHeaders(): Map<String, List<String>> =
            delegate?.responseHeaders ?: emptyMap()

        override fun close() {
            try { delegate?.close() } finally { delegate = null }
        }
    }

    companion object {
        private val BLOCKED = setOf(
            "host", "content-length", "connection", "transfer-encoding",
            "range", "te", "trailer", "upgrade", "proxy-connection",
            "accept-encoding")
        private val CREDENTIALS = setOf(
            "cookie", "authorization", "proxy-authorization",
            "x-api-key", "api-key", "x-auth-token", "auth-token",
            "x-access-token", "access-token", "x-session-token")

        private fun isCredential(lower: String): Boolean =
            lower in CREDENTIALS || lower.endsWith("-token") ||
                lower.contains("api-key") || lower.contains("apikey")

        private fun isHeaderName(name: String): Boolean =
            name.isNotEmpty() && name.all {
                it in '!'..'~' && it !in "()<>@,;:\\\"/[]?={}"
            }

        internal fun cleanHeaderValue(value: String?): String =
            (value ?: "").replace(Regex("[\\r\\n\\u0000-\\u001f\\u007f]"), " ")
                .trim().take(4096)

        /** A referer must be a real http(s) URL with a host. */
        internal fun cleanReferer(value: String?): String? {
            val v = cleanHeaderValue(value)
            if (v.isEmpty() || v.any { it.isWhitespace() }) return null
            val uri = try { Uri.parse(v) } catch (e: Exception) { return null }
            val scheme = uri.scheme?.lowercase()
            val host = uri.host
            if ((scheme != "http" && scheme != "https") ||
                host.isNullOrEmpty()) return null
            // Browsers never send userinfo or the fragment in a
            // Referer: a page URL carrying either leaked credentials
            // to the stream host. Rebuild without them (path/query,
            // which referer gates may check, are kept).
            val hostPart = if (host.contains(':')) "[$host]" else host
            val port = if (uri.port > 0) ":${uri.port}" else ""
            val path = uri.encodedPath?.ifEmpty { "/" } ?: "/"
            val query = uri.encodedQuery?.let { "?$it" } ?: ""
            return "$scheme://$hostPart$port$path$query"
        }

        internal fun hostOf(url: String?): String? {
            if (url.isNullOrBlank()) return null
            return try {
                Uri.parse(url.trim()).host?.lowercase()?.ifEmpty { null }
            } catch (e: Exception) { null }
        }

        private fun originOf(url: String): String? {
            val uri = try { Uri.parse(url) } catch (e: Exception) { return null }
            val scheme = uri.scheme ?: return null
            val host = uri.host ?: return null
            val hostPart = if (host.contains(':')) "[$host]" else host
            val port = if (uri.port > 0) ":${uri.port}" else ""
            return "$scheme://$hostPart$port/"
        }
    }
}

/** Subtitle files are often UTF-16 or windows-1252, not UTF-8:
 *  decoding those as UTF-8 showed mojibake cues (39). */
private fun decodeSubs(bytes: ByteArray): String {
    if (bytes.size >= 2 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xFE.toByte())
        return String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE)
    if (bytes.size >= 2 && bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte())
        return String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE)
    return try {
        Charsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .decode(java.nio.ByteBuffer.wrap(bytes)).toString()
    } catch (e: Exception) {
        String(bytes, java.nio.charset.Charset.forName("windows-1252"))
    }
}

private fun readLimited(input: java.io.InputStream): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    while (true) {
        val n = input.read(buffer)
        if (n < 0) return out.toByteArray()
        out.write(buffer, 0, n)
        require(out.size() <= 4_000_000) { "File is too large" }
    }
}

private fun http(url: String, headers: Map<String, String> = emptyMap(), body: String? = null): ByteArray {
    // Subtitle Worker/zip/link only: https or nothing, so a Worker
    // reply can never bounce the app to a cleartext fetch.
    require(url.startsWith("https://", true)) { "Subtitle link is not https" }
    val c = java.net.URL(url).openConnection() as java.net.HttpURLConnection
    c.connectTimeout = 15000
    c.readTimeout = 60000
    headers.forEach { (k, v) ->
        val value = ScopedHttpDataSourceFactory.cleanHeaderValue(v)
        if (k.isNotBlank() && value.isNotEmpty() &&
            k.none { it == ':' || it.isWhitespace() }) {
            c.setRequestProperty(k.trim(), value)
        }
    }
    if (body != null) {
        c.doOutput = true
        c.setRequestProperty("Content-Type", "application/json")
        c.outputStream.use { it.write(body.toByteArray()) }
    }
    try {
        require(c.responseCode in 200..299) { "HTTP ${c.responseCode}" }
        return c.inputStream.use { readLimited(it) }
    } finally {
        c.disconnect()
    }
}

/** Online subtitle search via the Worker only — no API keys in the app (97).
 *  Worker contract (keys stay in Worker secrets):
 *  GET  /subs?query=<name>&lang=<en|bn|ja|hi|ar>
 *       -> {"results":[{"title":"...","fileId":123,"zip":"https://..."}]}
 *  GET  /subs/download?fileId=<id> -> .srt/.vtt text, or {"link":"https://..."}
 */
private object SubSearch {
    class Result(val title: String, val fileId: Int = 0, val zip: String = "")
    private const val WORKER = "https://onair-ai.tausif01729.workers.dev"

    fun find(query: String, language: String): List<Result> {
        val q = java.net.URLEncoder.encode(query.lowercase(), "UTF-8")
        val data = JSONObject(String(http("$WORKER/subs?query=$q&lang=$language")))
            .optJSONArray("results") ?: JSONArray()
        val found = mutableListOf<Result>()
        for (i in 0 until minOf(data.length(), 25)) {
            // One non-object row threw and killed the whole search.
            val a = data.optJSONObject(i) ?: continue
            found.add(Result(a.optString("title", "Subtitle ${i + 1}").take(160),
                fileId = a.optInt("fileId", 0), zip = a.optString("zip", "")))
        }
        return found
    }

    fun download(r: Result): String {
        if (r.zip.isNotEmpty()) {
            require(r.zip.startsWith("https://", true)) { "Subtitle link is not https" }
            java.util.zip.ZipInputStream(http(r.zip).inputStream()).use { zip ->
                var entries = 0
                while (true) {
                    val entry = zip.nextEntry ?: break
                    // Entry-count cap: a zip of 100k tiny entries
                    // kept the search spinning decompressing skips.
                    if (++entries > 50) break
                    val name = entry.name.lowercase()
                    if (!entry.isDirectory &&
                        (name.endsWith(".srt") || name.endsWith(".vtt")))
                        return decodeSubs(readLimited(zip))
                }
            }
            error("No .srt file inside")
        }
        require(r.fileId > 0) { "No subtitle file id" }
        val body = String(http("$WORKER/subs/download?fileId=${r.fileId}"))
        val link = try { JSONObject(body).optString("link", "") } catch (e: Exception) { "" }
        return if (link.startsWith("https://", true)) String(http(link)) else body
    }
}

/** Draws a loaded subtitle file over the video, so the stream never restarts. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class ExternalSubs(val screen: Activity, val player: () -> ExoPlayer?, val view: () -> PlayerView?) {
    private class Line(val from: Long, val to: Long, var text: String)
    private var lines = listOf<Line>()
    private var offset = 0L
    private var shown: String? = null
    @Volatile private var generation = 0
    @Volatile private var translating = false
    @Volatile private var translated = false
    @Volatile private var translatedTarget = "" // "bn" / "ja"
    // Indices already translated: a mid-film failure then retry must
    // not re-send (and re-translate) those lines as if they were source.
    private val translatedIdx: MutableSet<Int> =
        java.util.Collections.synchronizedSet(mutableSetOf())
    private val handler = Handler(Looper.getMainLooper())
    // Async translate/load callbacks can land after Back/destroy:
    // a Toast on a dead activity window can throw BadToken.
    private fun toast(text: String, long: Boolean = false) {
        if (screen.isFinishing || screen.isDestroyed) return
        try {
            Toast.makeText(screen, text,
                if (long) Toast.LENGTH_LONG else Toast.LENGTH_SHORT).show()
        } catch (e: Exception) { /* window already gone */ }
    }
    private val tick = object : Runnable {
        override fun run() {
            try { tickBody() } catch (e: Exception) { }
            handler.postDelayed(this, 200)
        }
        private fun tickBody() {
            val at = (player()?.currentPosition ?: 0) - offset
            // Overlapping cues (two speakers): first-match hid the
            // second speaker for the whole overlap.
            val text = lines.filter { at >= it.from && at <= it.to }
                .map { it.text }.distinct().joinToString("\n")
            if (text != shown) {
                shown = text
                view()?.subtitleView?.setCues(
                    if (text.isEmpty()) emptyList() else listOf(androidx.media3.common.text.Cue.Builder().setText(text).build()))
            }
        }
    }

    fun load(source: String) {
        val time = Regex("(?:(\\d+):)?(\\d\\d):(\\d\\d)[,.](\\d{3})")
        fun ms(m: MatchResult) = m.groupValues.drop(1)
            .map { (it.toLongOrNull() ?: 0L).coerceIn(0L, 100_000L) }
            .let { (h, min, s, part) -> ((h * 60 + min) * 60 + s) * 1000 + part }
        val parsed = source.removePrefix("\uFEFF").replace("\r", "").split(Regex("\n\\s*\n")).mapNotNull { block ->
            val rows = block.trim().lines()
            val at = rows.indexOfFirst { "-->" in it }
            if (at < 0) return@mapNotNull null
            val times = time.findAll(rows[at]).toList()
            if (times.size < 2) return@mapNotNull null
            val text = rows.drop(at + 1).joinToString("\n")
                .replace(Regex("<[^>]*>|\\{[^}]*\\}"), "").trim().take(2000)
            if (text.isEmpty()) null else Line(ms(times[0]), ms(times[1]), text)
        }.sortedBy { it.from }.take(20_000)
        if (parsed.isEmpty()) {
            toast("Subtitle পড়া গেল না")
            return
        }
        clear()
        lines = parsed
        player()?.let {
            it.trackSelectionParameters = it.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
        }
        tick.run()
        toast("Subtitle: ${parsed.size} lines")
    }

    fun shift(ms: Long) { offset += ms }

    fun clear() {
        generation++
        translating = false
        handler.removeCallbacks(tick)
        if (lines.isNotEmpty()) try {
            view()?.subtitleView?.setCues(emptyList())
        } catch (e: Exception) { }
        lines = emptyList()
        translated = false
        translatedTarget = ""
        translatedIdx.clear()
        offset = 0
        shown = null
    }

    /**
     * AI subtitle translation (part 39): Bangla ("bn", spoken-common
     * + glossary) and Japanese ("ja", natural) share this path.
     * Worker-only, no key in app.
     * Worker contract (full spec: reports/WORKER-SPECS-C.md):
     *   POST /subtr {"lines":[<=40 strings],"target":"bn"|"ja",
     *                "style":"spoken-common"|"natural","glossary":1|0}
     *        -> 200 {"lines":[same count, same order, translated]}
     *   Errors: 400 bad shape, 429 rate limited, 502 model failed.
     * The Worker must preserve count/order and return "" for "" input;
     * the client rejects a mismatched count instead of shifting lines.
     * Sends 40 lines at a time, starting from what is playing now, then
     * wraps to the beginning. Repeated lines come from an in-memory cache.
     */
    fun translate(target: String = "bn") {
        val name = if (target == "ja") "Japanese" else "Bangla"
        if (translating) {
            toast("Translation চলছে…")
            return
        }
        if (translated && translatedTarget == target) {
            // Second tap re-translated the translated lines themselves.
            toast("$name subtitle আগেই তৈরি")
            return
        }
        if (translatedIdx.isNotEmpty() && translatedTarget.isNotEmpty() &&
            translatedTarget != target) {
            // Source lines are already partly translated; translating
            // them again into another language would garble them.
            toast("আগে subtitle আবার load করুন, তারপর $name করুন", long = true)
            return
        }
        if (lines.isEmpty()) {
            toast("আগে subtitle file নিন বা search করুন")
            return
        }
        val all = lines
        val run = ++generation
        val now = (player()?.currentPosition ?: 0) - offset
        val start = all.indexOfFirst { it.to >= now }.coerceAtLeast(0)
        val source = all.map { it.text }
        translatedTarget = target
        translating = true
        toast("Translating…")
        kotlin.concurrent.thread {
            val cache = mutableMapOf<String, String>()
            var done = translatedIdx.size
            var quarterShown = 0
            // Batches respect the Worker contract (<=40 lines AND
            // ~8 KB): 40 long lines in one body got a 400 and the
            // whole film stayed untranslated (39).
            // Worker caps a line at 1000 chars: one merged/oversize
            // cue 400'd every batch and the whole film stayed
            // untranslated. Skip only those cues, translate the rest.
            val skipped = all.indices.count {
                it !in translatedIdx && source[it].length > 1000
            }
            val order = (all.indices.drop(start) + all.indices.take(start))
                .filter { it !in translatedIdx && source[it].length <= 1000 }
            val batches = mutableListOf<List<Int>>()
            var cur = mutableListOf<Int>()
            var curChars = 0
            for (i in order) {
                // Worker cap is bytes: CJK/Bangla chars are 3 bytes
                // each, char count under-measured the body.
                val len = source[i].toByteArray(Charsets.UTF_8).size + 8
                if (cur.isNotEmpty() && (cur.size >= 40 || curChars + len > 7000)) {
                    batches.add(cur); cur = mutableListOf(); curChars = 0
                }
                cur.add(i); curChars += len
            }
            if (cur.isNotEmpty()) batches.add(cur)
            for (batch in batches) {
                if (run != generation) return@thread // a newer run owns `translating`
                val todo = batch.filter { source[it] !in cache }
                var answer: JSONArray? = null
                var failure: Exception? = null
                // One retry: a single model/rate-limit hiccup must not
                // abandon the rest of the film untranslated.
                for (attempt in 0..1) {
                    if (todo.isEmpty()) break
                    try {
                        val body = JSONObject()
                            .put("lines", JSONArray(todo.map { source[it] }))
                            .put("target", target)
                            .put("style", if (target == "bn") "spoken-common" else "natural")
                            .put("glossary", if (target == "bn") 1 else 0)
                        val got = JSONObject(String(http(
                            "https://onair-ai.tausif01729.workers.dev/subtr",
                            body = body.toString()))).getJSONArray("lines")
                        require(got.length() == todo.size) {
                            "Worker returned ${got.length()} lines for ${todo.size}"
                        }
                        answer = got
                        failure = null
                        break
                    } catch (e: Exception) {
                        failure = e
                        if (attempt == 0) Thread.sleep(1500)
                    }
                }
                if (todo.isNotEmpty() && answer == null) {
                    screen.runOnUiThread {
                        if (run == generation) toast(
                            if (failure?.message?.contains("HTTP 404") == true)
                                "$name subtitle Worker route এখনো live হয়নি — original subtitle-ই রইল"
                            else
                                "Translation থেমে গেল: ${failure?.message}",
                            long = true)
                    }
                    if (run == generation) translating = false
                    return@thread
                }
                answer?.let { got ->
                    todo.forEachIndexed { i, n ->
                        cache[source[n]] = got.optString(i, source[n])
                    }
                }
                // Mark in this thread: the UI apply below is async, and
                // the final translated check must see every batch.
                // A blank answer is NOT done: marking it made retry
                // skip that cue forever with the original text.
                for (n in batch) {
                    if (!cache[source[n]].isNullOrBlank()) translatedIdx.add(n)
                }
                done = translatedIdx.size
                val pct = if (all.isEmpty()) 100 else done * 100 / all.size
                screen.runOnUiThread {
                    if (run == generation) {
                        batch.forEach { n ->
                            // Blank translation for a non-blank line would
                            // blank the cue; keep the original instead.
                            cache[source[n]]?.takeIf { it.isNotBlank() }
                                ?.let { all[n].text = it }
                        }
                        if (pct >= (quarterShown + 1) * 25 && pct < 100) {
                            quarterShown = pct / 25
                            toast("$name subtitle $pct%")
                        }
                    }
                }
            }
            if (run == generation) {
                translating = false
                translated = translatedIdx.size >= all.size
            }
            screen.runOnUiThread {
                if (run == generation) toast(
                    if (done >= all.size) "$name subtitle তৈরি ($done lines)"
                    else "$name subtitle $done/${all.size} lines" +
                        if (skipped > 0) " ($skipped বড় line বাদ)" else "",
                    long = true)
            }
        }
    }
}
