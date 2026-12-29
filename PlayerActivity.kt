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
import android.animation.Animator
import android.animation.ObjectAnimator
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Color
import android.graphics.ColorMatrix
import android.graphics.Typeface
import android.util.Base64
import android.util.TypedValue
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.LayerDrawable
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
import android.widget.ImageView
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
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlayerActivity : Activity() {
    private var player: ExoPlayer? = null
    // Mini -> main handoff (Ruposh 2026-12-24): true when this
    // activity adopted the mini player's own ExoPlayer
    // (SharedMiniPlayer). It is never released here; back
    // returns it to the mini page with buffer/position intact.
    private var sharedAdopted = false
    private var sharedIntent = false
    private var queueUrls: List<String> = emptyList()
    // Removed in onDestroy: an adopted shared player outlives
    // this activity, a stale listener must not act for it.
    private var playerListener: Player.Listener? = null
    private var playerView: PlayerView? = null
    private var bar: View? = null
    // Real liquid-glass backdrop for the main player bars /
    // centre buttons (Ruposh 2026-12-29: flat grey read).
    private var glassLayer: GlassBackdropView? = null
    private var glassFrame: Bitmap? = null
    private var glassLoopOn = false
    private val glassTick = object : Runnable {
        override fun run() {
            if (!glassLoopOn) return
            captureGlassFrame()
            sleeper.postDelayed(this, 120L)
        }
    }
    private var locked = false
    private var current = 0
    private var last = -1
    private var ratio = 0f // 0 = the video's own shape
    private var heading: TextView? = null
    // OnairTV in-player channel overlay (old gbShowOv / edDeco /
    // pkDeco / javShowOv): identity arrives as intent extras from
    // lib/live.dart via bridge.play; empty = no overlay at all.
    // The layer is non-touchable and sits under the glass
    // controls, so every existing control keeps working.
    private var ovChannel = ""
    private var ovLogoB64 = ""
    private var ovTitles: List<String> = emptyList()
    private var ovCredits: List<String> = emptyList()
    private var ovRoot: FrameLayout? = null
    private var ovLogo: ImageView? = null
    private var ovEq: LinearLayout? = null
    private var ovBandTop: View? = null
    private var ovBandBottom: View? = null
    private var ovRow: LinearLayout? = null
    private var ovRowLabel: TextView? = null
    private var ovRowBar: View? = null
    private var ovRowTitle: TextView? = null
    private var ovPremium: LinearLayout? = null
    private var ovPremTitle: TextView? = null
    private var ovPremLine: View? = null
    private var ovPremCredit: TextView? = null
    private var ovNextRow: LinearLayout? = null
    private var ovNextTitle: TextView? = null
    private var ovKey = ""
    private var ovWidth = 0
    private var ovT0 = 0L
    private val ovAnimators = mutableListOf<Animator>()
    private var booster: android.media.audiofx.LoudnessEnhancer? = null
    private var stalls = 0 // times this channel stopped to buffer
    private var failures = 0 // consecutive source failures (auto-next cap)
    // Delayed auto-next generation: any manual move / retry / item
    // transition invalidates a pending fallback, so it cannot yank
    // playback away 700 ms after the user already acted.
    private var fallbackGen = 0
    private var fallbackTarget = -1 // item the pending fallback seeks to
    private var wasReady = false
    // Stall watchdog + fallback budget (set in onCreate):
    // queueSize/hasMetas/maxFallbacks mirror the local queue so
    // overlayTick can auto-next a buffering-forever source.
    private var queueSize = 0
    private var hasMetasQueue = false
    private var maxFallbacks = -1 // -1 = every item once
    private var stallTicks = 0
    private var stallPosMs = -1L
    private var stallRetries = 0
    private val sleeper = Handler(Looper.getMainLooper())
    private val sleep = Runnable { panel?.dismiss(); finish() }
    private var panel: android.app.Dialog? = null
    private val subs = ExternalSubs(this, { player }, { playerView?.subtitleView })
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
    private var playButton: ImageView? = null
    private var prevButton: ImageView? = null
    private var nextButton: ImageView? = null
    private var lastBtn: ImageView? = null
    private var moreSetter: ((Boolean) -> Unit)? = null
    private var playShown: Boolean? = null
    private var seekBackButton: Button? = null
    private var seekFwdButton: Button? = null
    private var seekBar: android.widget.SeekBar? = null
    private var timeLabel: TextView? = null
    private var liveBadge: TextView? = null
    private var spinner: View? = null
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
            stallWatchdog()
            sleeper.postDelayed(this, 400L)
        }
    }

    /**
     * A source that buffers forever fires no PlaybackException,
     * so error auto-next never ran: spinner forever (the JAV
     * "website plays, app doesn't" shape). Buffering +
     * playWhenReady + frozen position = dead source: ~5 s
     * before the first frame (click-to-play budget, black
     * 0:00/0:00 must auto-next, not sit), ~10 s mid-play so a
     * brief network dip does not throw away a good source:
     * auto-next like an error (same position on cross-source
     * VOD), or re-prepare a single/live stream up to 3 times,
     * then the honest error box. Layout untouched.
     */
    private fun stallWatchdog() {
        val p = player ?: return
        if (p.playbackState != Player.STATE_BUFFERING ||
            !p.playWhenReady || errorBox?.visibility == View.VISIBLE) {
            stallTicks = 0
            stallPosMs = p.currentPosition
            if (p.playbackState == Player.STATE_READY) stallRetries = 0
            return
        }
        if (p.currentPosition != stallPosMs) {
            stallPosMs = p.currentPosition
            stallTicks = 0
            return
        }
        if (++stallTicks < if (wasReady) 25 else 13) return
        stallTicks = 0
        val failedAt = p.currentMediaItemIndex
        val cap = if (maxFallbacks >= 0) maxFallbacks
            else (queueSize - 1).coerceAtLeast(0)
        val next = when {
            failedAt + 1 < queueSize -> failedAt + 1
            shortsMode && queueSize > 1 -> 0
            else -> -1
        }
        if (next >= 0 && failures < cap) {
            failures++
            totalFailures++
            lastError = "stall-timeout"
            fallbackTarget = next
            fallbackGen++
            val pos = if (hasMetasQueue && !p.isCurrentMediaItemLive)
                p.currentPosition.coerceAtLeast(0L) else 0L
            toast("এই source চলল না, পরেরটা দেখছি ($failures/$cap)")
            p.seekTo(next, pos)
            p.prepare()
            p.play()
        } else if (stallRetries < 3) {
            stallRetries++
            p.prepare()
            p.play()
        } else {
            errorText?.text =
                "Stream সময়মতো সাড়া দেয়নি।\nstall-timeout"
            errorBox?.visibility = View.VISIBLE
        }
    }

    // SharedPreferences getters ClassCast on a wrong-typed stored
    // value (Dart set() writes strings; native restore writes
    // Int/Long): one bad key crashed onCreate/onStop/remember.
    private fun prefStr(p: android.content.SharedPreferences, k: String): String? =
        try { p.getString(k, null) } catch (e: Exception) { try { p.all[k]?.toString() } catch (_: Exception) { null } }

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
            // HDPlay4u /range/<token>[.js|.html] and MLBD
            // mlbd-hls*.workers.dev/(m|hly)/<token> are HLS
            // playlists, not landing pages: the .html 1080
            // variant was dropped here as HTML. Same narrow
            // shapes as Dart isDirectStreamUrl/isSlowHlsShape.
            Regex("""^/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$""")
                .containsMatchIn(path) ||
            (Regex("""^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$""")
                    .containsMatchIn(host) &&
                Regex("""^/(m|hly)/[a-z0-9_-]{40,}$""")
                    .containsMatchIn(path)) ||
            // JAV GIGA proven stream: HLS playlist named
            // master.txt on javplayers.com/cdn/hls/…; JavMost
            // only server: extensionless CDN MP4 on
            // (cdn.)mostplayer/dooplayer.com/stream?t=…
            // (ftyp-proven before seating). Same narrow
            // exemption as bridge.dart/mini_player; embed
            // pages (/video/<id>, /e/<id>) stay landing.
            (path.endsWith(".txt") &&
                Regex("""hls|playlist|index|stream""").containsMatchIn(path)) ||
            ((host == "mostplayer.com" || host.endsWith(".mostplayer.com") ||
                host == "dooplayer.com" || host.endsWith(".dooplayer.com")) &&
                path.contains("/stream")) ||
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
                """streamhihi\.com|maxstream\.org|zumivids\.com|javhdz\.today|""" +
                """supremejav\.com|evsishere\.xyz|playmogo\.com|ds2play\.[a-z]+|""" +
                """f4s[a-z0-9-]*\.[a-z]+|f4jav\.xyz|sexjavhd\.online|""" +
                """videplay\.us|streambeast\.upn\.one|javplayers\.com|""" +
                """dooplayer\.com|vsembed\.[a-z]+|findjav\.com|javside\.[a-z]+|""" +
                """emturbovid\.[a-z]+|emturbovip\.com|playmate\.to|mxdrop\.[a-z]+|""" +
                """mixdroop\.[a-z]+|asianembed\.[a-z]+|streamsb\.[a-z]+|""" +
                """sbplay\.[a-z]+|goload\.[a-z]+|fembed\.[a-z]+|""" +
                """streamlare\.com|upstream\.to|vidoza\.net|waaw\.to|""" +
                """megaplay\.buzz|rabbitstream\.net|dokicloud\.one|""" +
                """vidcloud\.[a-z]+|javclan\.com|javship\.tv)$""")
                .containsMatchIn(host)) {
            return true
        }
        return Regex("""/(e|embed|player|watch)/[a-z0-9._~%/-]+$""").containsMatchIn(path) ||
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
        // Main player page = screen always on, automatic, no
        // Settings toggle (Ruposh 2026-12-25). Cleared in
        // onDestroy; this window is gone then anyway.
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
        val rawSubs = intent.getStringArrayListExtra("subs") ?: arrayListOf<String>()
        val chInfo = keptIndices.map { rawSubs.getOrNull(it) ?: "" }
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
            .ifEmpty { "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36" }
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
        // Show cross-source queue meta (bridge `metas`):
        // "site|audio|quality|label" per item, same landing filter
        // alignment as names/referers. Drives the old watch page's
        // Source / Audio / Quality menus; empty on live/YouTube/JAV
        // queues, whose menus stay track-only.
        val rawMetas = intent.getStringArrayListExtra("metas") ?: arrayListOf()
        val metas = keptIndices.map { rawMetas.getOrNull(it) ?: "" }
        // Adaptive YouTube rows: separate audio track per item,
        // same landing-filter alignment as names/referers/metas.
        val rawAudioUrls =
            intent.getStringArrayListExtra("audioUrls") ?: arrayListOf()
        val audioUrls = keptIndices.map { rawAudioUrls.getOrNull(it) ?: "" }
        // OnairTV overlay identity (bridge `overlay`): channel id
        // + logo + per-item title/credit, same landing-filter
        // alignment as names. Unknown/absent id = no overlay.
        ovChannel = (intent.getStringExtra("overlay") ?: "").take(40)
        ovLogoB64 = (intent.getStringExtra("overlayLogo") ?: "")
            .take(262144)
        val rawOvTitles =
            intent.getStringArrayListExtra("overlayTitles") ?: arrayListOf()
        ovTitles = keptIndices.map {
            (rawOvTitles.getOrNull(it) ?: "").take(200)
        }
        val rawOvCredits =
            intent.getStringArrayListExtra("overlayCredits") ?: arrayListOf()
        ovCredits = keptIndices.map {
            (rawOvCredits.getOrNull(it) ?: "").take(200)
        }
        ovT0 = System.currentTimeMillis()
        val hasMetas = metas.any { it.contains('|') }
        queueSize = urls.size
        hasMetasQueue = hasMetas
        maxFallbacks = intent.getIntExtra("maxFallbacks", -1)
        // Series episode context from the mini player.
        val epSeason = intent.getIntExtra("epSeason", 0)
        val epEpisode = intent.getIntExtra("epEpisode", 0)
        val epTotal = intent.getIntExtra("epTotal", 0)
        val epSeasons = intent.getIntegerArrayListExtra("epSeasons")
            ?.filter { it > 0 }?.sorted() ?: emptyList()
        val epMode = epEpisode > 0
        var epAutoAdvanced = false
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
        val dsFactory = DefaultDataSource.Factory(this, http)
        queueUrls = urls
        sharedIntent = intent.getBooleanExtra("shared", false)
        // Adopt the mini player's ExoPlayer when it is really on
        // this queue item: same stream, buffer and exact
        // position continue in the main player, no reload.
        val adopted = if (sharedIntent) SharedMiniPlayer.player
            ?.takeIf { SharedMiniPlayer.url == urls[startIndex] }
            else null
        sharedAdopted = adopted != null
        if (sharedAdopted) SharedMiniPlayer.inMain = true
        val p = adopted ?: try {
            ExoPlayer.Builder(this)
                // Decoder fallback (mini already had it, main did
                // not): first-choice decoder failing/slow left
                // black or frame-frozen video with audio running.
                .setRenderersFactory(
                    DefaultRenderersFactory(this)
                        .setEnableDecoderFallback(true))
                // Was ExoPlayer defaults (50 s min=max, 2.5 s to
                // first frame, 5 s rebuffer): slow first frame and
                // long freeze after every dip on a 50 Mbps line.
                // Start on ~0.8 s, keep 15-60 s ahead so a dip is
                // ridden out instead of freezing; time thresholds
                // win over byte thresholds (1080p byte cap was
                // cutting the buffer short). Quality/ABR untouched:
                // highest variant still selected by the track
                // selector, it just starts sooner and stalls less.
                .setLoadControl(
                    DefaultLoadControl.Builder()
                        .setBufferDurationsMs(15000, 60000, 800, 2500)
                        .setPrioritizeTimeOverSizeThresholds(true)
                        .setBackBuffer(0, false)
                        .build())
                .setMediaSourceFactory(DefaultMediaSourceFactory(dsFactory))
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
        if (!sharedAdopted && prefStr(settings, "boost") == "1") {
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
        // Adopted: a new max size can force a track switch and
        // rebuffer the handed-over stream; keep mini's tracks.
        if (!sharedAdopted) limit?.takeIf { it > 0 }?.let {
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
        } else {
            // Loop default OFF (Ruposh 2026-12-28): an adopted
            // shared player could carry REPEAT_ONE/ALL from a
            // previous video/shorts session and replay this one.
            // Only the Loop button turns repeat on.
            p.repeatMode = Player.REPEAT_MODE_OFF
        }
        // Workflow-written layout: a drifted/missing player_view
        // threw InflateException/ClassCast here, after the player
        // was built. Release it and leave cleanly.
        val view = try {
            layoutInflater.inflate(R.layout.player_view, null) as PlayerView
        } catch (e: Exception) {
            // Adopted shared player goes back to the mini page.
            if (sharedAdopted) SharedMiniPlayer.restoreToMini()
            else try { p.release() } catch (_: Exception) { }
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
        // ===== Onair 2.0 player layout (same as the old app) =====
        // Top glass bar (back | title | info), centre prev/play/next,
        // bottom glass panel: seek row + expandable icon row.
        val night = View(this).apply {
            setBackgroundColor(Color.argb(140, 0, 0, 0))
            visibility = View.GONE
        }
        val actions = HashMap<String, () -> Unit>()
        var aspect = start
        if (!shorts && start == 8) view.postDelayed({ zoom(1.2f, 1.2f) }, 300)
        if (!shorts && start == 7) view.postDelayed({ cutBorders() }, 600)
        var enhLevel = 0
        var subSel = 0
        var sleepMin = 0
        var mirrored = false
        // Old watch-page menus over the cross-source queue:
        // Source grouped by website, Audio by language + website,
        // Quality by file quality + website. Switching keeps the
        // exact position and play state. Track pickers stay one
        // row below for dual-audio files / HLS variants.
        fun metaParts(i: Int): List<String> =
            (metas.getOrNull(i) ?: "").split('|')
        fun baseName(i: Int): String = (names.getOrNull(i) ?: "")
            .replace(Regex("\\s*[\\(\\[][^\\)\\]]*[\\)\\]]"), "").trim().lowercase()
        fun sameName(cur: Int): List<Int> {
            val n = baseName(cur)
            return if (n.isEmpty()) emptyList() else urls.indices.filter { baseName(it) == n }
        }
        fun sourceCount(cur: Int): Int {
            val tagged = urls.indices.count { !metaParts(it).getOrNull(0).isNullOrEmpty() }
            return if (tagged > 0) tagged else sameName(cur).size
        }
        // End-of-video rule (Ruposh 2026-12-28): loop only
        // when Loop is ON. The queue holds alternate sources
        // of the SAME title/episode (Show metas / same name),
        // so ExoPlayer auto-advancing at the end replayed the
        // same video from the next source = unwanted loop.
        // Pause at the end of such an item; a genuinely next
        // episode/video (different name, no metas) still
        // auto-advances, and shorts keep queue looping.
        fun refreshPauseAtEnd() {
            val cur = p.currentMediaItemIndex
            val nxt = cur + 1
            val sameContent = !shortsMode &&
                p.repeatMode != Player.REPEAT_MODE_ONE &&
                nxt in urls.indices &&
                !p.isCurrentMediaItemLive &&
                ((hasMetas && metaParts(cur).getOrNull(0)
                    ?.isNotEmpty() == true &&
                    metaParts(nxt).getOrNull(0)
                        ?.isNotEmpty() == true) ||
                    (baseName(cur).isNotEmpty() &&
                        baseName(cur) == baseName(nxt)))
            try { p.pauseAtEndOfMediaItems = sameContent }
            catch (_: Exception) { }
        }
        fun switchVariant(idx: Int) {
            if (idx !in urls.indices) return
            if (idx == p.currentMediaItemIndex) return
            val pos = if (p.isCurrentMediaItemLive) C.TIME_UNSET
                else p.currentPosition.coerceAtLeast(0L)
            val wasPlaying = p.playWhenReady
            p.seekTo(idx, pos)
            p.playWhenReady = wasPlaying
            showUi()
        }
        fun variantMenu(kind: String) {
            val cur = p.currentMediaItemIndex
            val entries = mutableListOf<Pair<Int, String>>()
            when (kind) {
                "src" -> {
                    for (i in urls.indices) {
                        val m = metaParts(i)
                        if (m.getOrNull(0).isNullOrEmpty()) continue
                        val extra = listOfNotNull(
                            m.getOrNull(1)?.takeIf { it.isNotEmpty() },
                            m.getOrNull(2)?.toIntOrNull()
                                ?.takeIf { it > 0 }?.let { "${it}p" },
                            m.getOrNull(3)?.takeIf { it.isNotEmpty() })
                            .joinToString(" · ")
                        entries.add(i to
                            if (extra.isEmpty()) m[0]
                            else "${m[0]} — $extra")
                    }
                    val same = sameName(cur)
                    if (entries.isEmpty() && same.size > 1) same.forEachIndexed { n, i ->
                        entries.add(i to "Source ${n + 1} · ${names[i]}")
                    }
                }
                "aud" -> {
                    val seen = mutableSetOf<String>()
                    for (i in urls.indices) {
                        val m = metaParts(i)
                        val audio = m.getOrNull(1) ?: ""
                        if (audio.isEmpty()) continue
                        if (!seen.add("$audio|${m.getOrNull(0) ?: ""}")) {
                            continue
                        }
                        entries.add(i to "$audio — ${m.getOrNull(0) ?: ""}")
                    }
                }
                else -> {
                    val seen = mutableSetOf<String>()
                    for (i in urls.indices) {
                        val m = metaParts(i)
                        val q = m.getOrNull(2)?.toIntOrNull() ?: 0
                        if (q <= 0) continue
                        if (!seen.add("$q|${m.getOrNull(0) ?: ""}|" +
                                (m.getOrNull(3) ?: ""))) continue
                        entries.add(i to
                            "${q}p · ${m.getOrNull(0) ?: ""}" +
                                (m.getOrNull(3)?.takeIf { it.isNotEmpty() }
                                    ?.let { " · $it" } ?: ""))
                    }
                    entries.sortByDescending {
                        metaParts(it.first).getOrNull(2)?.toIntOrNull() ?: 0
                    }
                }
            }
            if (entries.isEmpty()) {
                when (kind) {
                    "aud" -> pick(C.TRACK_TYPE_AUDIO, "Audio track", "Auto")
                    "qual" -> pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto")
                    else -> toast("অন্য কোনো source নেই")
                }
                return
            }
            val labels = entries.map { it.second }.toMutableList()
            if (kind == "aud") labels.add("Audio tracks in this stream…")
            if (kind == "qual") labels.add("Quality in this stream (Auto)…")
            val selectedAt = entries.indexOfFirst { it.first == cur }
                .takeIf { it >= 0 } ?: entries.indexOfFirst {
                    metaParts(it.first).getOrNull(0) ==
                        metaParts(cur).getOrNull(0)
                }
            val title = when (kind) {
                "src" -> "Source"
                "aud" -> "Audio"
                else -> "Quality"
            }
            choose(title, labels, selectedAt, leftAlign = true) { picked ->
                if (picked < entries.size) {
                    switchVariant(entries[picked].first)
                } else if (kind == "aud") {
                    pick(C.TRACK_TYPE_AUDIO, "Audio track", "Auto")
                } else {
                    pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto")
                }
            }
        }
        actions["src"] = { variantMenu("src") }
        actions["qual"] = {
            if (hasMetas) variantMenu("qual")
            else pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto")
        }
        actions["aud"] = {
            if (hasMetas) variantMenu("aud")
            else pick(C.TRACK_TYPE_AUDIO, "Audio track", "Auto")
        }
        actions["cc"] = {
            // JAV code in the title gets its own first row: code
            // search only, like the old app (Ruposh 2026-12-25).
            val jav = SubSearch.javCode((heading?.text ?: "").toString())
            // Old CC menu order (txm): Off, Translate to Bangla,
            // Translate to Japanese, Search subtitles, Load from
            // device. JAV code row + any-language translate are
            // Ruposh's 2026-12-25 additions, kept in old places.
            val rows = mutableListOf("Off")
            if (jav != null) rows.add("JAV subtitle · $jav")
            rows.addAll(listOf("Translate to Bangla", "Translate to Japanese",
                "Translate subtitle…", "Search subtitles",
                "Load from device…", "Tracks in this stream",
                "Shift 0.5s earlier", "Shift 0.5s later"))
            val off = if (jav != null) 1 else 0
            choose("Subtitles", rows, subSel, leftAlign = true,
                note = "Supports .srt and .vtt text subtitles.") {
                when {
                    it == 0 -> {
                        subSel = 0
                        subs.clear()
                        p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
                    }
                    jav != null && it == 1 -> { subSel = 1; searchSubs(jav) }
                    it == 1 + off -> { subSel = 1 + off; subs.translate("bn", "Bangla") }
                    it == 2 + off -> { subSel = 2 + off; subs.translate("ja", "Japanese") }
                    it == 3 + off -> { subSel = 3 + off; pickTranslateLanguage() }
                    it == 4 + off -> searchSubs()
                    it == 5 + off -> {
                        resumeAfterPick = p.isPlaying
                        try {
                            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), 41)
                        } catch (e: Exception) {
                            resumeAfterPick = false
                            toast("File বাছার app পাওয়া যায়নি")
                        }
                    }
                    it == 6 + off -> pick(C.TRACK_TYPE_TEXT, "Subtitle", "Off") { subs.clear() }
                    it == 7 + off -> { subs.shift(-500); toast("Subtitle 0.5s earlier") }
                    else -> { subs.shift(500); toast("Subtitle 0.5s later") }
                }
            }
        }
        val aspectLabels = listOf("Original / Fit", "Stretch", "Fill (crop to fill)", "1:1", "4:3",
            "16:9", "21:9", "Smart stretch (cut black borders)", "Crop (zoomed)", "Auto")
        val aspectRatios = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9, 0f, 0f, 0f)
        // Old menu order (indices stay the saved-pref numbers).
        val aspectOrder = listOf(0, 9, 3, 4, 5, 6, 2, 8, 1, 7)
        fun setAspect(it: Int) {
            aspect = it
            // Persist as the default for every next video/mini.
            settings.edit().putString("aspect", it.toString()).apply()
            view.resizeMode = when (it) {
                1, 7 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
                2, 8 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
                else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
            }
            ratio = aspectRatios[it]
            applyRatio(p.videoSize)
            zoom(if (it == 8) 1.2f else 1f, if (it == 8) 1.2f else 1f)
            if (it == 7) view.postDelayed({ cutBorders() }, 300)
        }
        actions["asp"] = {
            choose("Aspect ratio", aspectOrder.map { aspectLabels[it] },
                aspectOrder.indexOf(aspect)) { setAspect(aspectOrder[it]) }
        }
        // Fullscreen button: quick Original <-> Fill-the-screen switch.
        actions["fs"] = {
            if (aspect == 2) { setAspect(0); toast("Original / Fit") }
            else { setAspect(2); toast("Fill screen") }
        }
        var muteBtn: ImageView? = null
        var enhBtn: ImageView? = null
        var mirBtn: ImageView? = null
        var loopBtn: ImageView? = null
        actions["mute"] = {
            p.volume = if (p.volume > 0f) 0f else 1f
            muteBtn?.setImageDrawable(iconDrawable(if (p.volume > 0f) "vol" else "mute", 17))
            toast(if (p.volume > 0f) "Sound on" else "Muted")
        }
        actions["mir"] = {
            val surface = view.videoSurfaceView
            if (surface != null) {
                surface.scaleX = -surface.scaleX
                mirrored = !mirrored
                setActive(mirBtn, "mir", mirrored)
            }
        }
        actions["enh"] = {
            choose("Quality enhancer", listOf("Off", "Low", "Medium", "High"), enhLevel,
                leftAlign = true,
                note = "Sharpens and adds contrast and colour for a clearer, richer picture. It cannot add real detail.") {
                enhLevel = it
                enhance(it)
                setActive(enhBtn, "enh", it > 0)
            }
        }
        actions["last"] = {
            if (last >= 0 && last < p.mediaItemCount) {
                if (hasMetas) {
                    p.seekTo(last, p.currentPosition.coerceAtLeast(0L))
                } else p.seekToDefaultPosition(last)
            } else toast("আগের কোনো channel নেই")
        }
        actions["opt"] = { speedPanel() }
        actions["slp"] = {
            val minutes = intArrayOf(0, 15, 30, 45, 60, 90)
            choose("Sleep timer", minutes.map { if (it == 0) "Off" else "$it minutes" },
                minutes.indexOf(sleepMin)) {
                sleepMin = minutes[it]
                sleeper.removeCallbacks(sleep)
                if (minutes[it] > 0) sleeper.postDelayed(sleep, minutes[it] * 60_000L)
            }
        }
        actions["loop"] = {
            val on = p.repeatMode != Player.REPEAT_MODE_ONE
            p.repeatMode = if (on) Player.REPEAT_MODE_ONE
                else if (shortsMode) Player.REPEAT_MODE_ALL
                else Player.REPEAT_MODE_OFF
            setActive(loopBtn, "loop", on)
            refreshPauseAtEnd()
            toast(if (on) "Repeat on" else "Repeat off")
        }
        actions["pip"] = {
            if (Build.VERSION.SDK_INT >= 26) {
                try {
                    enterPictureInPictureMode(pipParams())
                } catch (e: Exception) {
                    Toast.makeText(this, "এই ফোনে PiP চালু করা যায়নি", Toast.LENGTH_SHORT).show()
                }
            }
        }
        actions["info"] = { info() }

        /** Glass icon button; every press re-shows the UI first. */
        fun ib(iconKey: String, label: String, key: String = iconKey): ImageView =
            glassIcon(iconKey, 32, 17, label) { showUi(); actions[key]?.invoke() }

        // ---- Top glass bar ----
        val srcTop = TextView(this).apply {
            text = "Source"
            textSize = 12f
            setTextColor(Color.WHITE)
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            gravity = Gravity.CENTER
            setPadding(dp(12), 0, dp(12), 0)
            isClickable = true
            background = glassBg(false, false, 16)
            setOnClickListener { showUi(); actions["src"]?.invoke() }
        }
        val subLine = TextView(this).apply {
            setTextColor(Color.argb(170, 255, 255, 255))
            textSize = 10.5f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            setShadowLayer(6f, 0f, 1f, Color.BLACK)
        }
        fun refreshSrc() {
            val line = chInfo.getOrNull(p.currentMediaItemIndex) ?: ""
            subLine.text = line
            subLine.visibility = if (line.isEmpty()) View.GONE else View.VISIBLE
            srcTop.visibility =
                if (sourceCount(p.currentMediaItemIndex) > 1) View.VISIBLE else View.GONE
        }
        refreshSrc()
        srcTop.visibility = if (sourceCount(startIndex) > 1) View.VISIBLE else View.GONE
        p.addListener(object : androidx.media3.common.Player.Listener {
            override fun onMediaItemTransition(item: androidx.media3.common.MediaItem?, reason: Int) {
                refreshSrc()
            }
        })
        val name = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 13.5f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            setShadowLayer(6f, 0f, 1f, Color.BLACK)
            text = names.getOrNull(startIndex) ?: ""
        }
        heading = name
        val infoB = ib("info", "Stream details")
        val head = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            background = glassBg(false, false, 21)
            setPadding(dp(5), dp(5), dp(5), dp(5))
            addView(glassCircle("‹", 32, 17f) { finish() }
                .also { it.contentDescription = "Back" },
                LinearLayout.LayoutParams(dp(32), dp(32)))
            val titles = LinearLayout(this@PlayerActivity).apply {
                orientation = LinearLayout.VERTICAL
                addView(name)
                addView(subLine)
            }
            addView(titles, LinearLayout.LayoutParams(0, -2, 1f).apply {
                setMargins(dp(10), 0, dp(10), 0)
            })
            addView(srcTop, LinearLayout.LayoutParams(-2, dp(32)).apply {
                setMargins(0, 0, dp(6), 0)
            })
            addView(infoB, LinearLayout.LayoutParams(dp(32), dp(32)))
        }

        // ---- Centre: previous | play/pause | next ----
        val centre = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            fun add(b: View, size: Int) = addView(b,
                LinearLayout.LayoutParams(dp(size), dp(size)).apply {
                    setMargins(dp(8), 0, dp(8), 0)
                })
            prevButton = glassIcon("prev", 54, 24, "Previous") {
                if (epMode && (epEpisode > 1 ||
                        epSeasons.any { it < epSeason })) {
                    // Prev EPISODE (cross-season: ep 0 = last
                    // ep of prev season, mini loader resolves).
                    if (epEpisode > 1) {
                        SharedMiniPlayer.pendingEpSeason = epSeason
                        SharedMiniPlayer.pendingEpEpisode = epEpisode - 1
                    } else {
                        SharedMiniPlayer.pendingEpSeason =
                            epSeasons.filter { it < epSeason }.max()
                        SharedMiniPlayer.pendingEpEpisode = 0
                        // ep 0 sentinel needs a marker: season
                        // set + episode 0; mini treats that as
                        // prev-season-last (see _returnFromMain).
                        SharedMiniPlayer.pendingEpEpisode = -1
                    }
                    finish()
                } else if (hasMetas && p.currentMediaItemIndex > 0) {
                    val pos = p.currentPosition.coerceAtLeast(0L)
                    p.seekTo(p.currentMediaItemIndex - 1, pos); p.play()
                } else if (p.hasPreviousMediaItem()) {
                    p.seekToPreviousMediaItem(); p.play()
                }
                showUi()
            }.also { add(it, 54) }
            playButton = glassIcon("pause", 68, 32, "Play or pause") { togglePlay() }
                .also { add(it, 68) }
            nextButton = glassIcon("next", 54, 24, "Next") {
                if (epMode && (epTotal <= 0 || epEpisode < epTotal ||
                        epSeasons.any { it > epSeason })) {
                    // Next EPISODE, never next source: unknown
                    // total still tries ep+1 (loader proves);
                    // season end crosses to next season E1.
                    if (epTotal <= 0 || epEpisode < epTotal) {
                        SharedMiniPlayer.pendingEpSeason = epSeason
                        SharedMiniPlayer.pendingEpEpisode = epEpisode + 1
                    } else {
                        SharedMiniPlayer.pendingEpSeason =
                            epSeasons.filter { it > epSeason }.min()
                        SharedMiniPlayer.pendingEpEpisode = 1
                    }
                    finish()
                } else if (hasMetas &&
                    p.currentMediaItemIndex + 1 < p.mediaItemCount) {
                    val pos = p.currentPosition.coerceAtLeast(0L)
                    p.seekTo(p.currentMediaItemIndex + 1, pos); p.play()
                } else if (p.hasNextMediaItem()) {
                    p.seekToNextMediaItem(); p.play()
                }
                showUi()
            }.also { add(it, 54) }
        }
        centreCluster = centre

        // ---- Bottom glass panel ----
        val times = TextView(this).apply {
            setTextColor(Color.argb(190, 255, 255, 255))
            textSize = 12.5f
            text = "0:00"
        }
        timeLabel = times
        val badge = TextView(this).apply {
            text = "LIVE"
            textSize = 12f
            setTextColor(Color.rgb(255, 69, 58))
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            visibility = View.GONE
        }
        liveBadge = badge
        val seek = android.widget.SeekBar(this).apply {
            max = 1000
            // Thin old-player track. Layer ids are mandatory or the
            // track never clips by progress (thick white slab bug).
            fun track(color: Int) = GradientDrawable().apply {
                cornerRadius = dp(1).toFloat()
                setColor(color)
                setSize(0, dp(2))
            }
            progressDrawable = android.graphics.drawable.LayerDrawable(arrayOf(
                track(Color.argb(60, 255, 255, 255)),
                android.graphics.drawable.ClipDrawable(
                    track(Color.WHITE), Gravity.START,
                    android.graphics.drawable.ClipDrawable.HORIZONTAL))).apply {
                setId(0, android.R.id.background)
                setId(1, android.R.id.progress)
                for (i in 0..1) {
                    setLayerHeight(i, dp(2))
                    setLayerGravity(i, Gravity.CENTER_VERTICAL or Gravity.FILL_HORIZONTAL)
                }
            }
            thumb = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setSize(dp(12), dp(12))
                setColor(Color.WHITE)
            }
            thumbOffset = dp(6)
            splitTrack = false
            setPadding(dp(6), dp(8), dp(6), dp(8))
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

        fun gap(b: View, w: Int = 32) = LinearLayout.LayoutParams(dp(w), dp(32)).apply {
            setMargins(dp(4), 0, dp(4), 0)
        }
        // Collapsed tail (right of LIVE): ...  speed  quality  aspect
        val tail = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        // Expanded row: the full icon set, right aligned, scrolls on narrow screens.
        val rowB = LinearLayout(this).apply {
            gravity = Gravity.END or Gravity.CENTER_VERTICAL
        }
        val rowBScroll = android.widget.HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            isFillViewport = true
            overScrollMode = View.OVER_SCROLL_NEVER
            visibility = View.GONE
            addView(rowB, FrameLayout.LayoutParams(-1, -2))
        }
        fun setMore(open: Boolean) {
            rowBScroll.visibility = if (open) View.VISIBLE else View.GONE
            tail.visibility = if (open) View.GONE else View.VISIBLE
        }
        moreSetter = { setMore(it) }

        val moreB = ImageView(this).apply {
            setImageDrawable(iconDrawable("more", 17))
            scaleType = ImageView.ScaleType.CENTER
            contentDescription = "More controls"
            isClickable = true
            setOnClickListener { setMore(true); showUi() }
        }
        tail.addView(moreB, LinearLayout.LayoutParams(dp(30), dp(32)))
        fun trio(): List<ImageView> = listOf(
            ib("opt", "Playback speed"), ib("qual", "Quality"), ib("asp", "Aspect ratio"))
        trio().forEach { tail.addView(it, gap(it)) }

        val muteB = ib("vol", "Mute", "mute"); muteBtn = muteB
        val lastB = ib("last", "Last channel"); lastBtn = lastB
        val audB = ib("aud", "Audio")
        val ccB = ib("cc", "Subtitles")
        val slpB = ib("slp", "Sleep timer").apply {
            // Night dimmer (new-app extra) stays reachable: long-press Sleep.
            setOnLongClickListener {
                night.visibility = if (night.visibility == View.VISIBLE) View.GONE else View.VISIBLE
                toast(if (night.visibility == View.VISIBLE) "Night dim on" else "Night dim off")
                true
            }
        }
        val enhB = ib("enh", "Quality enhancer"); enhBtn = enhB
        val mirB = ib("mir", "Mirror"); mirBtn = mirB
        val loopB = ib("loop", "Loop video"); loopBtn = loopB
        val fsB = ib("fs", "Fill screen")
        val lockB = ib("lock", "Lock screen")
        val rowBItems = mutableListOf<View>(muteB, lastB, audB, ccB, slpB, enhB, mirB, loopB)
        if (Build.VERSION.SDK_INT >= 26) rowBItems.add(ib("pip", "Picture in picture"))
        rowBItems.add(fsB); rowBItems.add(lockB)
        rowBItems.addAll(trio())
        rowBItems.forEach { rowB.addView(it, gap(it)) }
        setMore(false)

        val rowA = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(times)
            addView(seek, LinearLayout.LayoutParams(0, -2, 1f).apply {
                setMargins(dp(6), 0, dp(8), 0)
            })
            addView(badge, LinearLayout.LayoutParams(-2, -2).apply {
                setMargins(0, 0, dp(6), 0)
            })
            addView(tail)
        }
        val bottom = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = glassBg(false, false, 19)
            setPadding(dp(12), dp(3), dp(5), dp(3))
            addView(rowA, LinearLayout.LayoutParams(-1, -2))
            addView(rowBScroll, LinearLayout.LayoutParams(-1, -2))
        }
        val top = FrameLayout(this).apply {
            setPadding(dp(10), dp(10), dp(10), dp(10))
            // Keep clear of the camera hole in landscape.
            setOnApplyWindowInsetsListener { v, ins ->
                var l = 0
                var r = 0
                if (Build.VERSION.SDK_INT >= 28) ins.displayCutout?.let {
                    l = it.safeInsetLeft; r = it.safeInsetRight
                }
                v.setPadding(dp(10) + l, dp(10), dp(10) + r, dp(10))
                ins
            }
            // Backdrop glass layer UNDER every control: draws
            // the captured video frame, blurred + magnified,
            // inside each bar/button shape (see GlassBackdropView).
            val glass = GlassBackdropView(this@PlayerActivity)
            glassLayer = glass
            addView(glass, FrameLayout.LayoutParams(-1, -1))
            head.background = null
            bottom.background = null
            glass.panels = listOf(
                GlassPanel(head, 21f, false),
                GlassPanel(bottom, 19f, false),
                GlassPanel(prevButton, 0f, true),
                GlassPanel(playButton, 0f, true),
                GlassPanel(nextButton, 0f, true),
            )
            listOf(prevButton, playButton, nextButton).forEach {
                it?.background = null
            }
            addView(head, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))
            // Dead centre like the old frames.
            addView(centre, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
            addView(bottom, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
        }
        bar = top
        startGlassLoop() // UI starts visible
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
        actions["lock"] = {
            locked = true
            refreshPipParams()
            sleeper.removeCallbacks(hideUiRunnable)
            top.animate().cancel()
            top.visibility = View.GONE
            uiVisible = false
            shield.visibility = View.VISIBLE
        }

        val root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        // Pillarbox/letterbox stays plain black (old player); any
        // blurred sides are the channel's own broadcast frame.
        view.setBackgroundColor(Color.BLACK)
        root.addView(view, FrameLayout.LayoutParams(-1, -1))
        root.addView(night)
        // Channel title/logo overlay animation: above the video,
        // below every glass control, never takes a touch.
        buildChannelOverlay()?.let {
            ovRoot = it
            root.addView(it, FrameLayout.LayoutParams(-1, -1))
        }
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
                    fallbackGen++; failures = 0; stallRetries = 0; stallTicks = 0
                    errorBox?.visibility = View.GONE; p.prepare(); p.play(); showUi()
                })
                addView(glass("Next channel") {
                    fallbackGen++; failures = 0; stallRetries = 0; stallTicks = 0
                    errorBox?.visibility = View.GONE
                    if (p.hasNextMediaItem()) {
                        p.seekToNextMediaItem(); p.prepare(); p.play()
                    } else toast("আর কোনো source নেই")
                })
            })
        }
        errorBox = box
        errorText = message
        spinner = BufferRing(this).apply { visibility = View.GONE }
        // Old frames: a spinning ring around the play button.
        root.addView(spinner, FrameLayout.LayoutParams(dp(58), dp(58), Gravity.CENTER))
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
        if (sharedAdopted) wasReady =
            p.playbackState == Player.STATE_READY
        // JAVair live-sync start offset (46): bridge startSec -> startMs.
        // Adopted player is already at the exact position: no
        // pending seek may move it.
        var pendingStartMs = if (sharedAdopted) 0L else startPosMs
        val listener = object : Player.Listener {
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
                // End-of-episode autoplay (Ruposh 2026-12-29):
                // series episode in the main player rolls into
                // the next episode (season boundary included)
                // through the same mini-resolve path as the
                // Next button, where the prefetched/remembered
                // link seats at once. Loop ON wins: REPEAT_ONE
                // never reaches ENDED and is guarded anyway.
                // Unknown total never autoplays into a guess.
                // Movie/JAV/shorts have no epMode: untouched.
                if (playbackState == Player.STATE_ENDED &&
                    epMode && !shortsMode && !epAutoAdvanced &&
                    p.repeatMode != Player.REPEAT_MODE_ONE &&
                    !p.isCurrentMediaItemLive) {
                    val hasNext = (epTotal > 0 && epEpisode < epTotal) ||
                        (epTotal > 0 && epEpisode >= epTotal &&
                            epSeasons.any { it > epSeason })
                    if (hasNext) {
                        epAutoAdvanced = true
                        if (epEpisode < epTotal) {
                            SharedMiniPlayer.pendingEpSeason = epSeason
                            SharedMiniPlayer.pendingEpEpisode =
                                epEpisode + 1
                        } else {
                            SharedMiniPlayer.pendingEpSeason =
                                epSeasons.filter { it > epSeason }.min()
                            SharedMiniPlayer.pendingEpEpisode = 1
                        }
                        finish()
                        return
                    }
                }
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
                // Cross-source VOD queue: the next website resumes
                // at the same position, never from 0 (old Source
                // switch rule). Live/shorts keep starting fresh.
                val failedPosMs = if (hasMetas &&
                    !p.isCurrentMediaItemLive) {
                    p.currentPosition.coerceAtLeast(0L)
                } else 0L
                // Budget sized to the ready queue: every source
                // gets one try (the old 6-failure cap stranded a
                // good 8th server). Live channel queues pass a
                // small maxFallbacks so a dead channel does not
                // walk into neighbouring channels.
                val cap = if (maxFallbacks >= 0) maxFallbacks
                    else (urls.size - 1).coerceAtLeast(0)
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
                if (next >= 0 && failures < cap) {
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
                            pendingStartMs = failedPosMs
                            p.seekTo(next, failedPosMs)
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
                val wasFallback =
                    p.currentMediaItemIndex == fallbackTarget
                if (!wasFallback) failures = 0
                fallbackTarget = -1
                // Any real transition ends the first-item JAVair
                // offset's life (see onPlayerError).
                // Fallback resume position survives its own
                // transition so READY can clamp it near the end
                // when the next source is a shorter cut.
                if (p.currentMediaItemIndex != startIndex &&
                    !wasFallback) {
                    pendingStartMs = 0L
                }
                subs.clear()
                errorBox?.visibility = View.GONE
                refreshOverlay()
                stalls = 0
                wasReady = false
                refreshPauseAtEnd()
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
                // A track chosen for one channel does not apply to the next.
                // No prepare() here: ExoPlayer prepares the new item itself,
                // and re-preparing restarted buffering on every transition.
                p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                    .clearOverrides()
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
                    .build()
            }
        }
        playerListener = listener
        p.addListener(listener)
        // startMs = JAVair live offset inside the first item (46);
        // ExoPlayer seeks before first frame, seekbar/duration then
        // come from the real stream, not the schedule estimate.
        val items = urls.mapIndexed { i, u ->
            MediaItem.Builder().setUri(u)
                .apply {
                    ScopedHttpDataSourceFactory.mediaMimeType(u)
                        ?.let { setMimeType(it) }
                }
                .setMediaMetadata(MediaMetadata.Builder().setTitle(names[i]).build())
                .build()
        }
        if (sharedAdopted) {
            // Queue around the playing item WITHOUT touching it:
            // adding media sources never interrupts current
            // playback/buffer, and prev/next + Source/Audio/
            // Quality menus get the whole server queue. New
            // items use this activity's scoped factory (per-item
            // referers), the current item keeps the mini's.
            val sourceFactory = DefaultMediaSourceFactory(dsFactory)
            fun sourceOf(i: Int): androidx.media3.exoplayer.source.MediaSource {
                val audio = audioUrls.getOrNull(i) ?: ""
                return if (audio.startsWith("https://")) {
                    androidx.media3.exoplayer.source.MergingMediaSource(
                        sourceFactory.createMediaSource(items[i]),
                        androidx.media3.exoplayer.source
                            .ProgressiveMediaSource.Factory(dsFactory)
                            .createMediaSource(
                                MediaItem.Builder().setUri(audio).build()))
                } else {
                    sourceFactory.createMediaSource(items[i])
                }
            }
            try {
                if (startIndex > 0) {
                    p.addMediaSources(0,
                        (0 until startIndex).map { sourceOf(it) })
                }
                if (startIndex + 1 < items.size) {
                    p.addMediaSources(
                        (startIndex + 1 until items.size)
                            .map { sourceOf(it) })
                }
            } catch (e: Exception) {
                // Queue add failed: current stream still plays;
                // source switching just stays single-item.
            }
            // playWhenReady/position exactly as the mini left it.
        } else if (audioUrls.any { it.startsWith("https://") }) {
            // Adaptive YouTube rows are video-only: merge each
            // item's audio track (old app did the same) or the
            // picture plays silent. Items without an audio track
            // go through the default factory unchanged (HLS/muxed).
            val sourceFactory = DefaultMediaSourceFactory(dsFactory)
            p.setMediaSources(items.mapIndexed { i, item ->
                val audio = audioUrls.getOrNull(i) ?: ""
                if (audio.startsWith("https://")) {
                    androidx.media3.exoplayer.source.MergingMediaSource(
                        sourceFactory.createMediaSource(item),
                        androidx.media3.exoplayer.source
                            .ProgressiveMediaSource.Factory(dsFactory)
                            .createMediaSource(
                                MediaItem.Builder().setUri(audio).build()))
                } else {
                    sourceFactory.createMediaSource(item)
                }
            }, startIndex, startPosMs)
        } else {
            p.setMediaItems(items, startIndex, startPosMs)
        }
        refreshPauseAtEnd()
        if (!sharedAdopted) {
            p.prepare()
            p.playWhenReady = true
        }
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

    private val iconCache = HashMap<String, List<Pair<android.graphics.Path, Int>>>()

    /** Old-app line icons (exact SVG paths from Onair 2.0), drawn natively. */
    private fun iconDrawable(key: String, sizeDp: Int, tint: Int = Color.WHITE): IconDrawable {
        val parts = iconCache.getOrPut(key) {
            (OLD_ICONS[key] ?: emptyList()).mapNotNull { (d, mode) ->
                try {
                    androidx.core.graphics.PathParser.createPathFromPathData(d)?.let { it to mode }
                } catch (e: Exception) { null }
            }
        }
        return IconDrawable(parts, dp(sizeDp), tint)
    }

    private class GlassPanel(val view: View?, val radiusDp: Float,
                             val oval: Boolean)

    private fun startGlassLoop() {
        if (glassLoopOn || glassLayer == null) return
        glassLoopOn = true
        sleeper.post(glassTick)
    }

    private fun stopGlassLoop() {
        glassLoopOn = false
        sleeper.removeCallbacks(glassTick)
    }

    /**
     * Capture a small copy of the video frame for the glass
     * backdrop. TextureView.getBitmap at 384px wide, ~8x/s,
     * only while the UI is up: the upscale in onDraw is the
     * blur, so no per-frame shader or full-size copy. Any
     * failure (non-texture surface, secure content) leaves
     * the last frame / gradient fallback — never a crash,
     * never a blank bar.
     */
    private fun captureGlassFrame() {
        val layer = glassLayer ?: return
        if (!uiVisible || locked || layer.width == 0) return
        val tex = playerView?.videoSurfaceView as? TextureView ?: return
        if (tex.width == 0 || tex.height == 0) return
        try {
            val w = 384
            val h = (w * tex.height / tex.width).coerceIn(64, 384)
            val old = glassFrame
            val bmp = if (old != null && old.width == w && old.height == h)
                tex.getBitmap(old) else tex.getBitmap(w, h)
            if (bmp != null) {
                glassFrame = bmp
                val tl = IntArray(2); tex.getLocationInWindow(tl)
                val ll = IntArray(2); layer.getLocationInWindow(ll)
                layer.frame = bmp
                layer.frameRect.set(
                    (tl[0] - ll[0]).toFloat(), (tl[1] - ll[1]).toFloat(),
                    (tl[0] - ll[0] + tex.width).toFloat(),
                    (tl[1] - ll[1] + tex.height).toFloat())
                layer.invalidate()
            }
        } catch (_: Throwable) { /* keep last frame */ }
    }

    /**
     * Real liquid glass for the main player: one layer under
     * the controls drawing, inside each bar/button shape, the
     * video frame behind that exact position — blurred by
     * the small capture + upscale, magnified ~4% so the rim
     * bends the picture like a lens, bright specular rim on
     * top, warm bounce at the bottom, slight dark foot so
     * white text stays readable. Honest limit: this is a
     * captured-frame backdrop at ~8fps while the UI is up,
     * not a live per-pixel refraction of the surface (that
     * needs frame capture every frame = lag); motion inside
     * the glass therefore trails the video slightly.
     */
    private inner class GlassBackdropView(ctx: Context) : View(ctx) {
        var panels: List<GlassPanel> = emptyList()
        var frame: Bitmap? = null
        val frameRect = RectF()
        private val bmpPaint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val rimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
        }
        private val path = Path()
        private val rect = RectF()
        private val src = Rect()
        private val loc = IntArray(2)
        private val myLoc = IntArray(2)

        init { isClickable = false; isFocusable = false }

        override fun onDraw(canvas: Canvas) {
            getLocationInWindow(myLoc)
            for (panel in panels) {
                val v = panel.view ?: continue
                if (v.visibility != View.VISIBLE || v.width == 0) continue
                v.getLocationInWindow(loc)
                rect.set((loc[0] - myLoc[0]).toFloat(),
                    (loc[1] - myLoc[1]).toFloat(),
                    (loc[0] - myLoc[0] + v.width).toFloat(),
                    (loc[1] - myLoc[1] + v.height).toFloat())
                val alpha = (255 * v.alpha).toInt().coerceIn(0, 255)
                path.reset()
                if (panel.oval) path.addOval(rect, Path.Direction.CW)
                else path.addRoundRect(rect, dp(panel.radiusDp.toInt()).toFloat(),
                    dp(panel.radiusDp.toInt()).toFloat(), Path.Direction.CW)
                canvas.save()
                canvas.clipPath(path)
                val bmp = frame
                if (bmp != null && frameRect.width() > 0f) {
                    // Panel region of the frame, straight (no flip):
                    // the glass shows its own position's picture.
                    val sx = bmp.width / frameRect.width()
                    val sy = bmp.height / frameRect.height()
                    src.set(((rect.left - frameRect.left) * sx).toInt()
                            .coerceIn(0, bmp.width - 1),
                        ((rect.top - frameRect.top) * sy).toInt()
                            .coerceIn(0, bmp.height - 1),
                        ((rect.right - frameRect.left) * sx).toInt()
                            .coerceIn(1, bmp.width),
                        ((rect.bottom - frameRect.top) * sy).toInt()
                            .coerceIn(1, bmp.height))
                    // Lens: draw slightly magnified about the centre
                    // so edges bend outward like real glass.
                    val growX = rect.width() * 0.04f
                    val growY = rect.height() * 0.10f
                    val dst = RectF(rect.left - growX, rect.top - growY,
                        rect.right + growX, rect.bottom + growY)
                    bmpPaint.alpha = alpha
                    bmpPaint.colorFilter = ColorMatrixColorFilter(
                        ColorMatrix().apply { setSaturation(1.18f) })
                    canvas.drawBitmap(bmp, src, dst, bmpPaint)
                    bmpPaint.colorFilter = null
                } else {
                    fillPaint.color = Color.argb(alpha * 90 / 255, 30, 30, 38)
                    canvas.drawPath(path, fillPaint)
                }
                // Tint: light pooled at the top, dark foot for text.
                fillPaint.shader = LinearGradient(0f, rect.top, 0f, rect.bottom,
                    intArrayOf(Color.argb(alpha * 64 / 255, 255, 255, 255),
                        Color.argb(alpha * 10 / 255, 255, 255, 255),
                        Color.argb(alpha * 66 / 255, 0, 0, 0)),
                    floatArrayOf(0f, 0.45f, 1f), Shader.TileMode.CLAMP)
                canvas.drawRect(rect, fillPaint)
                fillPaint.shader = null
                canvas.restore()
                // Rim: bright specular top edge, faint warm bounce
                // bottom, thin outer stroke all round.
                rimPaint.strokeWidth = dp(1).toFloat()
                rimPaint.color = Color.argb(alpha * 110 / 255, 255, 255, 255)
                canvas.drawPath(path, rimPaint)
                canvas.save()
                canvas.clipRect(rect.left, rect.top, rect.right,
                    rect.top + rect.height() * 0.55f)
                rimPaint.strokeWidth = dp(2).toFloat() * 0.75f
                rimPaint.color = Color.argb(alpha * 190 / 255, 255, 255, 255)
                canvas.drawPath(path, rimPaint)
                canvas.restore()
                canvas.save()
                canvas.clipRect(rect.left, rect.bottom - rect.height() * 0.35f,
                    rect.right, rect.bottom)
                rimPaint.color = Color.argb(alpha * 70 / 255, 255, 220, 195)
                canvas.drawPath(path, rimPaint)
                canvas.restore()
            }
        }
    }

    /**
     * Liquid-glass look for every player surface (top bar, seek
     * bar, button circles, popups): translucent body, bright
     * specular rim light from the top-left, faint warm bounce
     * at the bottom-right — the same read as the Flutter
     * LiquidGlass shader on the nav. Honest limit: a native
     * view over the video surface cannot refract/blur the
     * backdrop without capturing frames (per-frame cost, lag),
     * so bars/buttons are a layered-gradient approximation;
     * popup dialogs DO get real backdrop blur via the window
     * blur radius in side(). Static drawables: zero per-frame
     * cost while video plays. Active = bright white (toggle on).
     */
    private fun glassBg(active: Boolean, oval: Boolean, radiusDp: Int = 22): Drawable {
        fun layer(orientation: GradientDrawable.Orientation, colors: IntArray,
                  stroke: Int = 0): GradientDrawable =
            GradientDrawable(orientation, colors).apply {
                if (oval) shape = GradientDrawable.OVAL
                else cornerRadius = dp(radiusDp).toFloat()
                if (stroke != 0) setStroke(dp(1), stroke)
            }
        val body = layer(GradientDrawable.Orientation.TL_BR,
            if (active) intArrayOf(Color.argb(245, 255, 255, 255), Color.argb(228, 212, 212, 220))
            else intArrayOf(Color.argb(44, 255, 255, 255), Color.argb(6, 255, 255, 255),
                Color.argb(38, 190, 215, 255)),
            // fix2: rim stroke quieter — the directional spec
            // sheet below carries the light, not an even border.
            Color.argb(if (active) 235 else 130, 255, 255, 255))
        if (active) return body
        // Specular sheet: light pooled at the top rim, fading
        // to nothing by the middle (convex lens read).
        // Directional: light pooled top-LEFT, fading diagonally
        // to nothing bottom-right — same read as the Flutter
        // shader's specular rim (fix2, all glass one way).
        val spec = layer(GradientDrawable.Orientation.TL_BR,
            intArrayOf(Color.argb(140, 255, 255, 255), Color.argb(34, 255, 255, 255),
                Color.argb(0, 255, 255, 255)))
        // Faint counter-glint along the bottom edge only.
        val bounce = layer(GradientDrawable.Orientation.BOTTOM_TOP,
            intArrayOf(Color.argb(22, 255, 255, 255), Color.argb(0, 255, 255, 255)))
        return LayerDrawable(arrayOf(body, bounce, spec)).apply {
            setLayerInset(1, dp(1), dp(1), dp(1), dp(1))
            setLayerInset(2, dp(1), dp(1), dp(1), dp(1))
        }
    }

    /** Round glass icon button with a small press-scale (tactile feedback). */
    @android.annotation.SuppressLint("ClickableViewAccessibility")
    private fun glassIcon(key: String, sizeDp: Int, iconDp: Int, label: String,
                          action: () -> Unit): ImageView = ImageView(this).apply {
        setImageDrawable(iconDrawable(key, iconDp))
        scaleType = ImageView.ScaleType.CENTER
        contentDescription = label
        isClickable = true
        isFocusable = true
        background = glassBg(false, true)
        setOnClickListener { action() }
        setOnLongClickListener { toast(label); true }
        setOnTouchListener { v, e ->
            when (e.actionMasked) {
                android.view.MotionEvent.ACTION_DOWN ->
                    v.animate().scaleX(0.9f).scaleY(0.9f).setDuration(80).start()
                android.view.MotionEvent.ACTION_UP,
                android.view.MotionEvent.ACTION_CANCEL ->
                    v.animate().scaleX(1f).scaleY(1f).setDuration(140).start()
            }
            false
        }
    }

    /** Toggle look: bright white circle + dark icon when on (old frames). */
    private fun setActive(button: ImageView?, key: String, on: Boolean) {
        button ?: return
        button.background = glassBg(on, true)
        button.setImageDrawable(iconDrawable(key, 17,
            if (on) Color.rgb(18, 18, 22) else Color.WHITE))
    }

    /** One row of a side panel: glass pill; selected = white pill, dark text. */
    private fun optionRow(text: String, selected: Boolean, left: Boolean,
                          action: () -> Unit) = TextView(this).apply {
        this.text = if (selected && left) "✔  $text" else text
        textSize = 16f
        setTextColor(if (selected) Color.rgb(18, 18, 22) else Color.WHITE)
        if (selected) setTypeface(typeface, android.graphics.Typeface.BOLD)
        gravity = if (left) Gravity.CENTER_VERTICAL or Gravity.START else Gravity.CENTER
        setPadding(dp(18), 0, dp(18), 0)
        isClickable = true
        background = glassBg(selected, false, 18)
        alpha = if (text.endsWith("not available")) 0.5f else 1f
        setOnClickListener { action() }
    }

    /** Small pill (speed presets). */
    private fun chip(text: String, enabled: Boolean, action: () -> Unit) = TextView(this).apply {
        this.text = text
        textSize = 15f
        setTextColor(Color.WHITE)
        gravity = Gravity.CENTER
        isClickable = enabled
        this.isEnabled = enabled
        alpha = if (enabled) 1f else 0.4f
        background = glassBg(false, false, 20)
        setOnClickListener { action() }
    }

    /** Playback speed panel: slider 0.25x..4x + presets (recorded videos only). */
    private fun speedPanel() {
        val p = player ?: return
        val live = p.isCurrentMediaItemLive
        fun fmt(s: Float) = if (s % 1f == 0f) "${s.toInt()}×" else "${s}×"
        side("Playback speed") { list, _ ->
            val cur = label(fmt(p.playbackParameters.speed), 15f)
            val slider = android.widget.SeekBar(this).apply {
                max = 15
                progress = ((p.playbackParameters.speed * 4).roundToInt() - 1).coerceIn(0, 15)
                isEnabled = !live
                progressTintList = android.content.res.ColorStateList.valueOf(Color.WHITE)
                thumbTintList = android.content.res.ColorStateList.valueOf(Color.WHITE)
                setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(bar: android.widget.SeekBar, v: Int, user: Boolean) {
                        if (user) {
                            val s = (v + 1) / 4f
                            p.setPlaybackSpeed(s)
                            cur.text = fmt(s)
                        }
                    }
                    override fun onStartTrackingTouch(bar: android.widget.SeekBar) {}
                    override fun onStopTrackingTouch(bar: android.widget.SeekBar) {}
                })
            }
            val slider0 = slider
            val reset = chip("1×", !live) {
                p.setPlaybackSpeed(1f)
                slider0.progress = 3
                cur.text = fmt(1f)
            }
            list.addView(LinearLayout(this).apply {
                gravity = Gravity.CENTER_VERTICAL
                addView(cur, LinearLayout.LayoutParams(dp(54), -2))
                addView(slider, LinearLayout.LayoutParams(0, -2, 1f))
                addView(reset, LinearLayout.LayoutParams(dp(56), dp(40)).apply {
                    setMargins(dp(8), 0, 0, 0)
                })
            })
            val presets = floatArrayOf(1.25f, 1.5f, 1.75f, 2f, 3f, 4f)
            for (start in presets.indices step 4) {
                list.addView(LinearLayout(this).apply {
                    for (i in start until minOf(start + 4, presets.size)) {
                        val s = presets[i]
                        addView(chip(fmt(s), !live) {
                            p.setPlaybackSpeed(s)
                            slider0.progress = (s * 4).roundToInt() - 1
                            cur.text = fmt(s)
                        }, LinearLayout.LayoutParams(0, dp(40), 1f).apply {
                            setMargins(dp(3), dp(4), dp(3), dp(4))
                        })
                    }
                })
            }
            if (live) list.addView(label("Speed can only be changed on recorded videos, not live streams.", 12.5f)
                .apply { alpha = 0.7f })
        }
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
        background = glassBg(false, false, 24)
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
        // Same liquid glass as every other player button:
        // video shows through, specular rim keeps it readable
        // over bright scenes.
        background = glassBg(false, true)
        setOnClickListener { action() }
    }

    private fun showUi() {
        if (locked) return
        bar?.let { b ->
            b.animate().cancel()
            if (b.visibility != View.VISIBLE) { b.alpha = 0f; b.visibility = View.VISIBLE }
            b.animate().alpha(1f).setDuration(150).start()
        }
        uiVisible = true
        startGlassLoop()
        refreshOverlay()
        scheduleHide()
    }

    private fun hideUi() {
        stopGlassLoop()
        sleeper.removeCallbacks(hideUiRunnable)
        moreSetter?.invoke(false)
        uiVisible = false
        bar?.let { b ->
            b.animate().cancel()
            b.animate().alpha(0f).setDuration(150).withEndAction {
                if (!uiVisible) b.visibility = View.GONE
            }.start()
        }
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

    /** Puts the buffer ring exactly on the edge of the play button. */
    private fun alignRing() {
        val ring = spinner ?: return
        val btn = playButton ?: return
        ring.post {
            if (btn.width == 0 || ring.width == 0) return@post
            val a = IntArray(2); val b = IntArray(2)
            btn.getLocationInWindow(a); ring.getLocationInWindow(b)
            ring.translationX += (a[0] + btn.width / 2f) - (b[0] + ring.width / 2f)
            ring.translationY += (a[1] + btn.height / 2f) - (b[1] + ring.height / 2f)
        }
    }

    /** Thin spinning arc drawn on its own bounds edge. */
    private class BufferRing(c: android.content.Context) : View(c) {
        private val w = 2.5f * resources.displayMetrics.density
        private val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
            style = android.graphics.Paint.Style.STROKE
            strokeWidth = w
            strokeCap = android.graphics.Paint.Cap.ROUND
            color = Color.WHITE
        }
        private val box = android.graphics.RectF()
        override fun onDraw(canvas: android.graphics.Canvas) {
            box.set(w / 2, w / 2, width - w / 2, height - w / 2)
            val turn = (android.os.SystemClock.uptimeMillis() % 1000L) * 0.36f
            canvas.drawArc(box, turn - 90f, 100f, false, paint)
            postInvalidateOnAnimation()
        }
    }

    /** Keeps centre cluster, bottom panel and spinner truthful. */
    // ---- OnairTV channel overlay (old build-91 specs) ----
    // Old overlay em = videoWidth/100; here em = rootWidth/100,
    // positions/sizes/timings below are the old CSS/JS numbers.
    // Premium title (editv/Phonk only): simple white readable,
    // no box/aura/ring (Ruposh rule) — the old coloured 3D
    // text-shadow stack and particle pass stay out.
    private fun ovReducedMotion(): Boolean = try {
        android.provider.Settings.Global.getFloat(
            contentResolver,
            android.provider.Settings.Global.ANIMATOR_DURATION_SCALE,
            1f) == 0f
    } catch (e: Exception) { false }

    private fun ovText(sizeEm: Float, bold: Boolean = false,
                       italic: Boolean = false): TextView =
        TextView(this).apply {
            setTextColor(Color.WHITE)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            setShadowLayer(6f, 0f, 2f, Color.argb(200, 0, 0, 0))
            typeface = Typeface.create(
                Typeface.SANS_SERIF,
                when {
                    bold && italic -> Typeface.BOLD_ITALIC
                    bold -> Typeface.BOLD
                    italic -> Typeface.ITALIC
                    else -> Typeface.NORMAL
                })
            tag = sizeEm
        }

    private fun buildChannelOverlay(): FrameLayout? {
        val known = setOf("gaan-bangla", "gaan-bangla-logo", "pabna",
            "mastiii", "mtunes", "chillpill-japan", "editv",
            "phonk-hub", "jav-mism", "jav-mism-plus", "jav-gtj",
            "jav-neob")
        if (ovChannel !in known) return null
        val ch = ovChannel
        val root = FrameLayout(this).apply {
            isClickable = false
            isFocusable = false
            visibility = View.INVISIBLE
        }
        // Mastiii broadcast bands (old .msb): cyan/yellow top,
        // pink/yellow bottom, colours cross-fade on a 10-12 s loop.
        if (ch == "mastiii") {
            ovBandTop = View(this).apply {
                setBackgroundColor(Color.parseColor("#16cfd8"))
            }
            ovBandBottom = View(this).apply {
                setBackgroundColor(Color.parseColor("#ff7f80"))
            }
            root.addView(ovBandTop, FrameLayout.LayoutParams(-1, 0, Gravity.TOP))
            root.addView(ovBandBottom,
                FrameLayout.LayoutParams(-1, 0, Gravity.BOTTOM))
            if (!ovReducedMotion()) {
                listOf(
                    Triple(ovBandTop, "#16cfd8", "#f7c61c") to 10000L,
                    Triple(ovBandBottom, "#ff7f80", "#f7c61c") to 12000L
                ).forEach { (spec, dur) ->
                    val (band, from, to) = spec
                    ObjectAnimator.ofArgb(band, "backgroundColor",
                        Color.parseColor(from), Color.parseColor(to),
                        Color.parseColor(from)).apply {
                        duration = dur
                        repeatCount = ObjectAnimator.INFINITE
                        start()
                        ovAnimators.add(this)
                    }
                }
            }
        }
        // MTunes equalizer bars behind the logo (old .mtb):
        // 7 coloured bars bouncing on 0.8-1.3 s alternate loops.
        if (ch == "mtunes") {
            val colors = listOf("#89509f", "#2b2d80", "#3f6bb4",
                "#179448", "#f0ce14", "#d95d27", "#94191b")
            val heights = listOf(0.79f, 0.90f, 0.61f, 0.93f,
                1.0f, 0.77f, 0.83f)
            val durs = listOf(1100L, 850L, 1300L, 950L, 1200L,
                800L, 1050L)
            ovEq = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.BOTTOM
            }
            colors.forEachIndexed { i, c ->
                val bar = View(this).apply {
                    setBackgroundColor(Color.parseColor(c))
                    tag = heights[i]
                }
                ovEq?.addView(bar, LinearLayout.LayoutParams(0, 10, 1f)
                    .apply { setMargins(dp(1), 0, dp(1), 0) })
                if (!ovReducedMotion()) {
                    ObjectAnimator.ofFloat(bar, "scaleY", 0.55f, 1f)
                        .apply {
                            duration = durs[i]
                            repeatCount = ObjectAnimator.INFINITE
                            repeatMode = ObjectAnimator.REVERSE
                            start()
                            // Phase offset (negative startDelay
                            // throws on Android).
                            currentPlayTime = durs[i] / 3
                            ovAnimators.add(this)
                        }
                }
            }
            root.addView(ovEq, FrameLayout.LayoutParams(0, 0,
                Gravity.TOP or Gravity.END))
        }
        // Channel logo (exact embedded PNG from Dart). GaanBangla
        // main mode and the asset-less Pabna/Mastiii show none.
        val showLogo = ovLogoB64.isNotEmpty() && ch != "gaan-bangla"
        if (showLogo) {
            val bmp = try {
                val bytes = Base64.decode(ovLogoB64, Base64.DEFAULT)
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            } catch (e: Exception) { null }
            if (bmp != null) {
                ovLogo = ImageView(this).apply {
                    setImageBitmap(bmp)
                    scaleType = ImageView.ScaleType.FIT_CENTER
                    adjustViewBounds = true
                    alpha = when {
                        ch.startsWith("jav-") -> 0.7f
                        ch == "chillpill-japan" -> 0.8f
                        else -> 1f
                    }
                    tag = bmp.height.toFloat() / bmp.width.coerceAtLeast(1)
                }
                root.addView(ovLogo, FrameLayout.LayoutParams(0, 0,
                    Gravity.TOP or Gravity.END))
                if (!ovReducedMotion()) {
                    // editv gentle float (edFloat 5.2 s); Phonk
                    // beat pulse (pkB 1.72 s, scale to ~1.05).
                    val anim = when (ch) {
                        "editv" -> ObjectAnimator.ofFloat(
                            ovLogo, "translationY", 0f, -dp(3).toFloat())
                            .apply {
                                duration = 2600L
                                repeatCount = ObjectAnimator.INFINITE
                                repeatMode = ObjectAnimator.REVERSE
                            }
                        "phonk-hub" -> ObjectAnimator.ofFloat(
                            ovLogo, "scaleX", 1f, 1.05f, 1.02f, 1f)
                            .apply {
                                duration = 1720L
                                repeatCount = ObjectAnimator.INFINITE
                            }
                        else -> null
                    }
                    anim?.let { it.start(); ovAnimators.add(it) }
                    if (ch == "phonk-hub") {
                        ObjectAnimator.ofFloat(
                            ovLogo, "scaleY", 1f, 1.05f, 1.02f, 1f)
                            .apply {
                                duration = 1720L
                                repeatCount = ObjectAnimator.INFINITE
                                start()
                                ovAnimators.add(this)
                            }
                    }
                }
            }
        }
        if (ch == "editv" || ch == "phonk-hub") {
            // Premium title block. editv: bottom-centre, title
            // 4.4em + credit 1.85em. Phonk: top-left, title
            // 2.8em + credit 1.2em. White only, no box/aura/ring.
            ovPremTitle = ovText(if (ch == "editv") 4.4f else 2.8f,
                bold = true, italic = true)
            ovPremLine = View(this).apply {
                background = GradientDrawable(
                    GradientDrawable.Orientation.LEFT_RIGHT,
                    intArrayOf(Color.TRANSPARENT,
                        Color.argb(217, 255, 255, 255),
                        Color.TRANSPARENT))
            }
            ovPremCredit = ovText(if (ch == "editv") 1.85f else 1.2f,
                bold = true, italic = ch == "phonk-hub").apply {
                letterSpacing = 0.18f
            }
            ovPremium = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                alpha = 0f
                visibility = View.INVISIBLE
                addView(ovPremTitle)
                addView(ovPremLine, LinearLayout.LayoutParams(0, dp(2))
                    .apply { topMargin = dp(4) })
                addView(ovPremCredit, LinearLayout.LayoutParams(-2, -2)
                    .apply { topMargin = dp(4) })
            }
            root.addView(ovPremium, FrameLayout.LayoutParams(-2, -2,
                if (ch == "editv") Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                else Gravity.TOP or Gravity.START))
        }
        if (ch == "phonk-hub") {
            // Middle-split NEXT (old .pkx): bottom-centre star +
            // NEXT + next title, shown around the halfway point.
            ovNextTitle = ovText(2.1f, italic = true)
            ovNextRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                alpha = 0f
                visibility = View.INVISIBLE
                addView(ovText(2.1f, bold = true).apply {
                    text = "★ NEXT  "
                    letterSpacing = 0.22f
                })
                addView(ovNextTitle)
            }
            root.addView(ovNextRow, FrameLayout.LayoutParams(-2, -2,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL))
        }
        if (ch != "editv" && ch != "phonk-hub") {
            // Now/NEXT row (old .gbtx / .jvnm): label, coloured
            // bar, title. NEOB mirrors: title, bar, label on the
            // right (its logo sits top-left instead).
            val jav = ch.startsWith("jav-")
            ovRowLabel = ovText(if (jav) 1.62f else 1.75f,
                bold = ch == "mastiii")
            ovRowBar = View(this).apply {
                background = GradientDrawable().apply {
                    cornerRadius = dp(2).toFloat()
                    setColor(Color.parseColor(when (ch) {
                        "jav-neob" -> "#19b8ff"
                        "jav-gtj" -> "#d9a93a"
                        "jav-mism", "jav-mism-plus" -> "#9d3cf0"
                        "chillpill-japan" -> "#e60012"
                        "pabna" -> "#ffffff"
                        "mtunes" -> "#a97bd6"
                        else -> "#8fe88f"
                    }))
                }
            }
            ovRowTitle = ovText(if (jav) 1.62f else 1.75f,
                bold = ch == "mastiii")
            ovRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                alpha = 0f
                visibility = View.INVISIBLE
                if (ch == "mastiii") {
                    // Old .msx purple banner behind the text.
                    background = GradientDrawable().apply {
                        setColor(Color.parseColor("#7258ce"))
                    }
                }
                val gap = LinearLayout.LayoutParams(-2, -2)
                    .apply { setMargins(dp(6), 0, dp(6), 0) }
                if (ch == "jav-neob") {
                    addView(ovRowTitle)
                    addView(ovRowBar, gap)
                    addView(ovRowLabel)
                } else {
                    addView(ovRowLabel)
                    addView(ovRowBar, gap)
                    addView(ovRowTitle)
                }
            }
            root.addView(ovRow, FrameLayout.LayoutParams(-2, -2,
                Gravity.TOP or
                    if (ch == "jav-neob") Gravity.END else Gravity.START))
        }
        return root
    }

    /** Sizes/positions in old em units (em = width/100). */
    private fun layoutChannelOverlay(w: Int, h: Int) {
        val em = w / 100f
        fun px(v: Float) = (v * em).toInt().coerceAtLeast(1)
        fun textSize(tv: TextView?) {
            val sizeEm = tv?.tag as? Float ?: return
            tv.setTextSize(TypedValue.COMPLEX_UNIT_PX, sizeEm * em)
        }
        val ch = ovChannel
        ovBandTop?.layoutParams = FrameLayout.LayoutParams(
            -1, (h * 0.125f).toInt(), Gravity.TOP)
        ovBandBottom?.layoutParams = FrameLayout.LayoutParams(
            -1, (h * 0.135f).toInt(), Gravity.BOTTOM)
        // Logo box per old CSS (width em, right/top em).
        val logoW = when (ch) {
            "editv" -> 11.5f
            "phonk-hub" -> 13f
            "chillpill-japan" -> 6f
            "mtunes" -> 8f
            else -> if (ch.startsWith("jav-")) 11.1f else 14f
        }
        val logoRight = when (ch) {
            "editv" -> 4.2f
            "phonk-hub" -> 3.6f
            else -> if (ch.startsWith("jav-")) 3.9f else 6.4f
        }
        val logoTop = when (ch) {
            "editv" -> 3f
            "phonk-hub" -> 2.6f
            "mtunes" -> 3f
            else -> if (ch.startsWith("jav-")) 3.05f else 4.2f
        }
        ovLogo?.let { logo ->
            val aspect = logo.tag as? Float ?: 0.4f
            val lp = FrameLayout.LayoutParams(px(logoW),
                px(logoW * aspect),
                Gravity.TOP or
                    if (ch == "jav-neob") Gravity.START else Gravity.END)
            if (ch == "jav-neob") lp.leftMargin = px(4.9f)
            else lp.rightMargin = px(logoRight)
            lp.topMargin = px(logoTop)
            logo.layoutParams = lp
        }
        ovEq?.let { eq ->
            val lp = FrameLayout.LayoutParams(px(logoW), px(logoW * 0.55f),
                Gravity.TOP or Gravity.END)
            lp.rightMargin = px(logoRight)
            lp.topMargin = px(logoTop + logoW * 0.45f)
            eq.layoutParams = lp
            for (i in 0 until eq.childCount) {
                val bar = eq.getChildAt(i)
                val frac = bar.tag as? Float ?: 0.8f
                bar.layoutParams = LinearLayout.LayoutParams(
                    0, px(logoW * 0.55f * frac), 1f)
                    .apply { setMargins(dp(1), 0, dp(1), 0) }
                bar.post { bar.pivotY = bar.height.toFloat() }
            }
        }
        textSize(ovRowLabel); textSize(ovRowTitle)
        ovRowTitle?.maxWidth = px(34f)
        ovRowBar?.layoutParams = LinearLayout.LayoutParams(
            px(if (ch.startsWith("jav-")) 0.26f else 0.2f),
            px(if (ch.startsWith("jav-")) 2.7f else 1.6f))
            .apply { setMargins(dp(6), 0, dp(6), 0) }
        ovRow?.let { row ->
            val lp = FrameLayout.LayoutParams(-2, -2,
                Gravity.TOP or
                    if (ch == "jav-neob") Gravity.END else Gravity.START)
            when {
                ch.startsWith("jav-") -> {
                    lp.topMargin = px(3.7f)
                    if (ch == "jav-neob") lp.rightMargin = px(3.9f)
                    else lp.leftMargin = px(4.9f)
                }
                ch == "chillpill-japan" -> {
                    lp.topMargin = px(5.8f); lp.leftMargin = px(3.66f)
                }
                ch == "mastiii" -> {
                    lp.topMargin = px(8f); lp.leftMargin = px(3.66f)
                    row.setPadding(px(2f), px(0.6f), px(2.9f), px(0.6f))
                }
                else -> {
                    lp.topMargin = px(2.6f); lp.leftMargin = px(3.66f)
                }
            }
            row.layoutParams = lp
        }
        textSize(ovPremTitle); textSize(ovPremCredit)
        ovPremium?.let { prem ->
            val lp = FrameLayout.LayoutParams(-2, -2,
                if (ch == "editv")
                    Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                else Gravity.TOP or Gravity.START)
            if (ch == "editv") lp.bottomMargin = (h * 0.052f).toInt()
            else {
                lp.topMargin = px(2.6f); lp.leftMargin = px(3f)
            }
            prem.layoutParams = lp
        }
        ovNextRow?.let { next ->
            for (i in 0 until next.childCount) {
                (next.getChildAt(i) as? TextView)?.let { textSize(it) }
            }
            ovNextTitle?.maxWidth = px(40f)
            val lp = FrameLayout.LayoutParams(-2, -2,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
            lp.bottomMargin = (h * 0.05f).toInt()
            next.layoutParams = lp
        }
    }

    private fun ovFitTitle(tv: TextView?, maxWidthPx: Int) {
        tv ?: return
        val em = (ovRoot?.width ?: 0) / 100f
        val baseEm = tv.tag as? Float ?: return
        var size = baseEm * em
        tv.setTextSize(TypedValue.COMPLEX_UNIT_PX, size)
        val measured = tv.paint.measureText(tv.text.toString())
        if (measured > maxWidthPx && measured > 0f) {
            size *= maxWidthPx / measured
            tv.setTextSize(TypedValue.COMPLEX_UNIT_PX, size)
        }
    }

    private fun ovShow(view: View?, show: Boolean, premium: Boolean = false) {
        view ?: return
        view.animate().cancel()
        if (show) {
            view.visibility = View.VISIBLE
            if (premium && !ovReducedMotion()) {
                // Old edPunch/phktK feel, simplified: rise +
                // settle, 1.15 s, simple white, no box/aura/ring.
                view.alpha = 0f
                view.translationY = dp(18).toFloat()
                view.scaleX = 0.92f; view.scaleY = 0.92f
                view.animate().alpha(1f).translationY(0f)
                    .scaleX(1f).scaleY(1f).setDuration(1150L)
                    .setInterpolator(
                        android.view.animation.DecelerateInterpolator())
                    .start()
            } else {
                view.animate().alpha(1f).setDuration(450L).start()
            }
        } else if (view.visibility == View.VISIBLE) {
            view.animate().alpha(0f)
                .translationY(if (premium) dp(10).toFloat() else 0f)
                .setDuration(if (premium) 600L else 450L)
                .withEndAction {
                    view.visibility = View.INVISIBLE
                    view.translationY = 0f
                }.start()
        }
    }

    /**
     * Old timing windows, driven by the existing 400 ms tick:
     * editv/Phonk premium 5-15 s and last 15-5 s (dur > 35 s);
     * Phonk NEXT at the middle split (dur > 60 s, mid +/-5 s);
     * generic Now 10-20 s / last 20-10 s, NEXT at mid +/-5 s;
     * JAVair Now/Next flips every 30 s of wall clock.
     */
    private fun channelOverlayTick(p: ExoPlayer) {
        val root = ovRoot ?: return
        if (root.width == 0) return
        if (root.width != ovWidth) {
            ovWidth = root.width
            layoutChannelOverlay(root.width, root.height)
            ovKey = ""
        }
        val ready = p.playbackState == Player.STATE_READY ||
            (wasReady && p.playbackState == Player.STATE_BUFFERING)
        if (ready && root.visibility != View.VISIBLE) {
            // Old logo/row fade-in (.5-.6 s opacity transition).
            root.visibility = View.VISIBLE
            root.alpha = 0f
            root.animate().alpha(1f).setDuration(550L).start()
        } else if (!ready) {
            root.visibility = View.INVISIBLE
            return
        }
        val ch = ovChannel
        val idx = p.currentMediaItemIndex
        val pos = p.currentPosition.coerceAtLeast(0L)
        val dur = p.duration
        val title = ovTitles.getOrNull(idx) ?: ""
        val nextTitle = ovTitles.getOrNull(idx + 1) ?: ""
        var label = ""
        var rowTitle = ""
        var rowOn = false
        var premiumOn = false
        var nextOn = false
        when {
            ch == "editv" || ch == "phonk-hub" -> {
                premiumOn = title.isNotEmpty() && dur > 0L &&
                    ((pos in 5000L..15000L) ||
                        (dur > 35000L && pos >= dur - 15000L &&
                            pos < dur - 5000L))
                nextOn = ch == "phonk-hub" && nextTitle.isNotEmpty() &&
                    dur > 60000L && pos >= dur / 2 - 5000L &&
                    pos < dur / 2 + 5000L
            }
            ch.startsWith("jav-") -> {
                val flip = ((System.currentTimeMillis() - ovT0) /
                    30000L) % 2L == 1L
                label = if (flip && nextTitle.isNotEmpty())
                    "Next" else "Now"
                rowTitle = if (label == "Next") nextTitle else title
                rowOn = rowTitle.isNotEmpty()
            }
            else -> {
                val nowOn = title.isNotEmpty() &&
                    ((pos in 10000L..20000L) ||
                        (dur > 50000L && pos >= dur - 20000L &&
                            pos < dur - 10000L))
                val midNext = nextTitle.isNotEmpty() && dur > 60000L &&
                    pos >= dur / 2 - 5000L && pos < dur / 2 + 5000L
                when {
                    nowOn -> { label = "Now"; rowTitle = title; rowOn = true }
                    midNext -> {
                        label = if (ch == "pabna") "Next" else "NEXT"
                        rowTitle = nextTitle; rowOn = true
                    }
                }
            }
        }
        val key = "$idx|$label|$rowTitle|$premiumOn|$nextOn|$title"
        if (key == ovKey) return
        val first = ovKey.isEmpty()
        ovKey = key
        if (ovRow != null) {
            ovRowLabel?.text = label
            ovRowTitle?.text = rowTitle
            if (ch == "mastiii") {
                (ovRowBar?.background as? GradientDrawable)?.setColor(
                    Color.parseColor(
                        if (label == "NEXT") "#29a3ff" else "#8fe88f"))
            }
            if (rowOn || !first) ovShow(ovRow, rowOn)
        }
        if (ovPremium != null) {
            ovPremTitle?.text = title
            ovPremCredit?.text =
                (ovCredits.getOrNull(idx) ?: "").uppercase()
            ovPremCredit?.visibility =
                if (ovPremCredit?.text.isNullOrEmpty())
                    View.GONE else View.VISIBLE
            ovFitTitle(ovPremTitle,
                (root.width * if (ch == "editv") 0.88f else 0.5f).toInt())
            val titleW = ovPremTitle?.paint
                ?.measureText(title)?.toInt() ?: 0
            ovPremLine?.layoutParams = LinearLayout.LayoutParams(
                (titleW * if (ch == "editv") 0.56f else 0.48f).toInt()
                    .coerceAtLeast(dp(24)), dp(2))
                .apply { topMargin = dp(4) }
            if (premiumOn || !first) ovShow(ovPremium, premiumOn,
                premium = true)
        }
        if (ovNextRow != null) {
            ovNextTitle?.text = nextTitle
            if (nextOn || !first) ovShow(ovNextRow, nextOn,
                premium = true)
        }
    }

    private fun refreshOverlay() {
        val p = player ?: return
        // playWhenReady, not isPlaying: buffering-to-play still
        // shows pause, and tapping it really pauses.
        val showPause = p.playWhenReady && p.playbackState != Player.STATE_ENDED
        if (playShown != showPause) {
            playShown = showPause
            playButton?.setImageDrawable(iconDrawable(if (showPause) "pause" else "play", 26))
        }
        val queue = p.mediaItemCount > 1
        lastBtn?.visibility = if (queue) View.VISIBLE else View.GONE
        prevButton?.visibility = if (queue) View.VISIBLE else View.GONE
        nextButton?.visibility = if (queue) View.VISIBLE else View.GONE
        prevButton?.alpha = if (p.hasPreviousMediaItem()) 1f else 0.35f
        nextButton?.alpha = if (p.hasNextMediaItem()) 1f else 0.35f
        val buffering = p.playbackState == Player.STATE_BUFFERING
        spinner?.visibility = if (buffering) View.VISIBLE else View.GONE
        if (buffering) alignRing()
        val live = p.isCurrentMediaItemLive
        liveBadge?.visibility = if (live) View.VISIBLE else View.GONE
        // Old live player has no -10/+10 (nothing to seek in a
        // live edge); VOD keeps them. DVR live (duration>0) too.
        val seekable = !live || p.duration > 0L
        seekBackButton?.visibility = if (seekable) View.VISIBLE else View.GONE
        seekFwdButton?.visibility = if (seekable) View.VISIBLE else View.GONE
        seekBar?.visibility = View.VISIBLE // old player: thin bar always shown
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
        channelOverlayTick(p)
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

    // Old app enhancer presets (contrast, saturation, sharpen):
    // slight colour boost only, never the heavy yellow cast.
    private fun enhance(level: Int) {
        val surface = playerView?.videoSurfaceView as? TextureView
        if (surface == null) { toast("এই stream-এ enhance চলবে না"); return }
        val preset = when (level) {
            1 -> floatArrayOf(1.03f, 1.02f, 0.90f)
            2 -> floatArrayOf(1.05f, 1.04f, 1.60f)
            3 -> floatArrayOf(1.08f, 1.07f, 2.30f)
            else -> null
        }
        if (preset == null) {
            if (Build.VERSION.SDK_INT >= 31) surface.setRenderEffect(null)
            surface.setLayerPaint(null)
        } else {
            var sharp = false
            if (Build.VERSION.SDK_INT >= 33) {
                // Android 13+: old app GPU shader = sharpen + contrast + colour.
                try {
                    val vw = player?.videoSize?.width ?: 0
                    val rad = if (vw > 0 && surface.width > 0)
                        (surface.width.toFloat() / vw).coerceIn(1f, 4f) else 1.5f
                    val sh = android.graphics.RuntimeShader(ENH_AGSL)
                    sh.setFloatUniform("uCon", preset[0])
                    sh.setFloatUniform("uSat", preset[1])
                    sh.setFloatUniform("uSharp", preset[2])
                    sh.setFloatUniform("uRad", rad)
                    surface.setLayerType(View.LAYER_TYPE_HARDWARE, null)
                    surface.setRenderEffect(
                        android.graphics.RenderEffect.createRuntimeShaderEffect(sh, "img"))
                    sharp = true
                } catch (_: Throwable) { }
            }
            if (!sharp) {
                // No shader: old slight contrast + colour only.
                if (Build.VERSION.SDK_INT >= 31) surface.setRenderEffect(null)
                val contrast = preset[0]
                val shift = 128f * (1f - contrast)
                val matrix = ColorMatrix().apply { setSaturation(preset[1]) }
                matrix.postConcat(ColorMatrix(floatArrayOf(
                    contrast, 0f, 0f, 0f, shift,
                    0f, contrast, 0f, 0f, shift,
                    0f, 0f, contrast, 0f, shift,
                    0f, 0f, 0f, 1f, 0f)))
                surface.setLayerPaint(Paint().apply { colorFilter = ColorMatrixColorFilter(matrix) })
            }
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

    /** Popup sheet: liquid-glass layers over the real window
     *  backdrop blur set in side() (Android 12+). */
    private fun sheet(): Drawable {
        fun layer(orientation: GradientDrawable.Orientation, colors: IntArray,
                  stroke: Int = 0) = GradientDrawable(orientation, colors).apply {
            cornerRadius = dp(26).toFloat()
            if (stroke != 0) setStroke(dp(1), stroke)
        }
        val body = layer(GradientDrawable.Orientation.TL_BR,
            intArrayOf(Color.argb(140, 120, 120, 135), Color.argb(140, 22, 20, 28),
                Color.argb(140, 18, 18, 24), Color.argb(145, 60, 66, 86)),
            Color.argb(150, 255, 255, 255))
        val spec = layer(GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.argb(56, 255, 255, 255), Color.argb(0, 255, 255, 255)))
        val bounce = layer(GradientDrawable.Orientation.BOTTOM_TOP,
            intArrayOf(Color.argb(30, 255, 214, 190), Color.argb(0, 255, 214, 190)))
        return LayerDrawable(arrayOf(body, bounce, spec)).apply {
            setLayerInset(1, dp(1), dp(1), dp(1), dp(1))
            setLayerInset(2, dp(1), dp(1), dp(1), dp(1))
        }
    }

    private fun label(value: String, size: Float) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
        setPadding(dp(4), dp(3), dp(4), dp(6))
    }

    /** Glass panel on the right side, like the old player. */
    private fun side(title: String, top: Boolean = false,
                     fill: (android.widget.LinearLayout, android.app.Dialog) -> Unit): android.app.Dialog {
        try { panel?.dismiss() } catch (e: Exception) { }
        val dialog = android.app.Dialog(this)
        dialog.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)
        val list = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
            addView(label(title, 17f).apply {
                setTypeface(typeface, android.graphics.Typeface.BOLD)
            })
        }
        fill(list, dialog)
        // Old menu: at most 60% of the screen height, scrolls inside.
        val scroller = object : android.widget.ScrollView(this) {
            override fun onMeasure(w: Int, h: Int) {
                super.onMeasure(w, View.MeasureSpec.makeMeasureSpec(
                    (resources.displayMetrics.heightPixels * 0.6f).toInt(),
                    View.MeasureSpec.AT_MOST))
            }
        }
        scroller.addView(list)
        dialog.setContentView(scroller)
        dialog.window?.apply {
            setBackgroundDrawable(sheet())
            clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
            attributes = attributes.apply {
                // Old frames: panel hangs above the bottom bar on the right
                // (details panel: top right).
                gravity = Gravity.END or (if (top) Gravity.TOP else Gravity.BOTTOM)
                x = dp(12)
                y = if (top) dp(76) else dp(100)
            }
        }
        dialog.setCanceledOnTouchOutside(true)
        // Async callers (subtitle search) can land after Back was
        // pressed: showing on a finishing activity throws
        // BadTokenException. Hand back the unshown dialog instead.
        if (isFinishing || isDestroyed) return dialog
        try { dialog.show() } catch (e: Exception) { return dialog }
        dialog.window?.setLayout(
            minOf(dp(320), resources.displayMetrics.widthPixels - dp(24)), -2)
        if (Build.VERSION.SDK_INT >= 31) {
            try { dialog.window?.setBackgroundBlurRadius(50) } catch (e: Exception) { }
        }
        dialog.window?.decorView?.systemUiVisibility = window.decorView.systemUiVisibility
        dialog.window?.clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
        panel = dialog
        return dialog
    }

    private fun choose(title: String, labels: List<String>, selected: Int = -1,
                       header: View? = null, searchable: Boolean = false,
                       leftAlign: Boolean = false, note: String? = null,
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
                    // A trailing hint line (not a choice) stays plain text.
                    if (value.startsWith("This stream offers")) {
                        rows.addView(label(value, 12.5f).apply { alpha = 0.7f })
                        return@forEachIndexed
                    }
                    rows.addView(optionRow(value, i == selected, leftAlign) {
                        dialog.dismiss(); showUi(); picked(i)
                    }, LinearLayout.LayoutParams(-1, dp(46)).apply {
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
            if (note != null) list.addView(label(note, 12.5f).apply { alpha = 0.7f })
        }
    }

    private fun info() {
        val p = player ?: return
        val body = label("", 13f)
        val meter = android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal)
        val dialog = side("Stream health", top = true) { list, _ -> list.addView(meter); list.addView(body) }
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

    /** Any-language subtitle translation, free: the same Google
     *  Translate engine subtitlestranslator.com runs in the page
     *  (its upload page only echoes the .srt into a Google widget;
     *  there is no server API), called directly per batch so the
     *  player never leaves for a website. Popular first, then the
     *  rest, searchable. */
    private fun pickTranslateLanguage() {
        val langs = listOf(
            "Bangla" to "bn", "Japanese" to "ja", "English" to "en",
            "Hindi" to "hi", "Urdu" to "ur", "Arabic" to "ar",
            "Spanish" to "es", "Korean" to "ko", "Chinese (Simplified)" to "zh-CN",
            "Chinese (Traditional)" to "zh-TW", "Portuguese" to "pt",
            "French" to "fr", "German" to "de", "Italian" to "it",
            "Russian" to "ru", "Turkish" to "tr", "Indonesian" to "id",
            "Malay" to "ms", "Thai" to "th", "Vietnamese" to "vi",
            "Tamil" to "ta", "Telugu" to "te", "Malayalam" to "ml",
            "Kannada" to "kn", "Marathi" to "mr", "Gujarati" to "gu",
            "Punjabi" to "pa", "Assamese" to "as", "Nepali" to "ne",
            "Sinhala" to "si", "Burmese" to "my", "Khmer" to "km",
            "Lao" to "lo", "Filipino" to "tl", "Persian" to "fa",
            "Pashto" to "ps", "Kurdish" to "ku", "Hebrew" to "he",
            "Greek" to "el", "Dutch" to "nl", "Polish" to "pl",
            "Ukrainian" to "uk", "Czech" to "cs", "Romanian" to "ro",
            "Hungarian" to "hu", "Swedish" to "sv", "Danish" to "da",
            "Norwegian" to "no", "Finnish" to "fi", "Bulgarian" to "bg",
            "Croatian" to "hr", "Serbian" to "sr", "Slovak" to "sk",
            "Slovenian" to "sl", "Lithuanian" to "lt", "Latvian" to "lv",
            "Estonian" to "et", "Albanian" to "sq", "Bosnian" to "bs",
            "Macedonian" to "mk", "Georgian" to "ka", "Armenian" to "hy",
            "Azerbaijani" to "az", "Kazakh" to "kk", "Uzbek" to "uz",
            "Mongolian" to "mn", "Swahili" to "sw", "Amharic" to "am",
            "Hausa" to "ha", "Yoruba" to "yo", "Igbo" to "ig",
            "Somali" to "so", "Catalan" to "ca", "Basque" to "eu",
            "Galician" to "gl", "Irish" to "ga", "Welsh" to "cy",
            "Icelandic" to "is", "Maltese" to "mt", "Esperanto" to "eo",
            "Latin" to "la", "Yiddish" to "yi", "Maori" to "mi",
            "Hawaiian" to "haw", "Samoan" to "sm", "Hmong" to "hmn")
        choose("Translate subtitle to", langs.map { it.first },
            searchable = true, leftAlign = true,
            note = "Free · current subtitle-ই translate হবে, video থামবে না") { n ->
            subs.translate(langs[n].second, langs[n].first)
        }
    }

    /** Old app subtitle search (sbd dialog, exact copy): glass
     *  sheet, back + search box + Search/Auto/Download, language
     *  chips, checkbox results, multi-select then Download.
     *  Sources: OpenSubtitles + Subdl (Worker, keys server-side)
     *  + SubtitleCat, ranked like the old app. JAV title/query:
     *  code only in the box. */
    private fun searchSubs(initial: String? = null) {
        if (isFinishing || isDestroyed) return
        val title = (heading?.text ?: "").toString()
        val jav0 = SubSearch.javCode(initial ?: title)
        val langs = listOf(
            "en" to "English", "bn" to "Bangla", "ja" to "Japanese",
            "hi" to "Hindi", "ar" to "Arabic", "es" to "Spanish",
            "fr" to "French", "de" to "German", "tr" to "Turkish",
            "ru" to "Russian")
        var lang = "en"
        var busy = false
        var results = listOf<SubSearch.Result>()
        val sel = mutableSetOf<Int>()
        val loaded = mutableSetOf<String>()

        val dialog = android.app.Dialog(this)
        dialog.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)
        fun pill(text: String, primary: Boolean, action: () -> Unit) =
            TextView(this).apply {
                this.text = text
                textSize = 15f
                gravity = Gravity.CENTER
                setPadding(dp(14), 0, dp(14), 0)
                setTextColor(if (primary) Color.rgb(18, 18, 22) else Color.WHITE)
                if (primary) setTypeface(typeface, android.graphics.Typeface.BOLD)
                isClickable = true
                background = glassBg(primary, false, 20)
                setOnClickListener { action() }
            }
        val input = android.widget.EditText(this).apply {
            setSingleLine()
            setTextColor(Color.WHITE)
            setHintTextColor(Color.argb(150, 255, 255, 255))
            hint = if (jav0 != null) "JAV code" else "Movie or series name"
            textSize = 16f
            setPadding(dp(16), dp(10), dp(16), dp(10))
            background = glassBg(false, false, 20)
            setText(initial ?: jav0 ?: title
                .replace(Regex("\\(.*?\\)|\\[.*?]"), "").trim())
            setSelection(text.length)
        }
        val msg = label("", 12.5f).apply { alpha = 0.75f }
        val resultBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        lateinit var downloadBtn: TextView
        lateinit var go: (Boolean) -> Unit
        fun refreshDownload() {
            downloadBtn.text =
                if (sel.isEmpty()) "Download" else "Download (${sel.size})"
            downloadBtn.alpha = if (sel.isEmpty() || busy) 0.4f else 1f
        }
        fun fill() {
            resultBox.removeAllViews()
            results.forEachIndexed { i, r ->
                val on = i in sel
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(dp(12), dp(8), dp(12), dp(8))
                    isClickable = true
                    background = glassBg(on, false, 18)
                    setOnClickListener {
                        if (busy) return@setOnClickListener
                        if (on) sel.remove(i) else sel.add(i)
                        fill(); refreshDownload()
                    }
                }
                row.addView(TextView(this).apply {
                    text = when {
                        on -> "☑"
                        r.key in loaded -> "✔"
                        else -> "☐"
                    }
                    textSize = 20f
                    gravity = Gravity.CENTER
                    setTextColor(if (on) Color.rgb(18, 18, 22) else Color.WHITE)
                }, LinearLayout.LayoutParams(dp(34), -2))
                val col = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                }
                col.addView(TextView(this).apply {
                    text = r.title
                    textSize = 15f
                    maxLines = 2
                    ellipsize = android.text.TextUtils.TruncateAt.END
                    setTypeface(typeface, android.graphics.Typeface.BOLD)
                    setTextColor(if (on) Color.rgb(18, 18, 22) else Color.WHITE)
                })
                col.addView(TextView(this).apply {
                    text = (if (i == 0 && results.size > 1) "★ " else "") + r.sub
                    textSize = 11f
                    alpha = 0.65f
                    setTextColor(if (on) Color.rgb(18, 18, 22) else Color.WHITE)
                })
                row.addView(col, LinearLayout.LayoutParams(0, -2, 1f))
                resultBox.addView(row, LinearLayout.LayoutParams(-1, -2).apply {
                    setMargins(0, dp(3), 0, dp(3))
                })
            }
            refreshDownload()
        }
        fun download(auto: Boolean) {
            if (busy || sel.isEmpty()) return
            val idx = sel.sorted()
            busy = true; refreshDownload()
            background({
                var ok = 0
                var first: String? = null
                val errors = mutableListOf<String>()
                for ((n, i) in idx.withIndex()) {
                    runOnUiThread {
                        msg.text = "Downloading ${n + 1} of ${idx.size}…"
                    }
                    try {
                        val text = SubSearch.download(results[i])
                        ok++
                        if (first == null) first = text
                        loaded.add(results[i].key)
                    } catch (e: Exception) {
                        errors.add(e.message ?: "failed")
                    }
                }
                Triple(ok, first, errors)
            }) { (ok, first, errors) ->
                busy = false
                sel.clear()
                if (first != null) subs.load(first)
                fill()
                msg.text = listOfNotNull(
                    if (ok > 1) "Downloaded $ok, first one loaded. Choose it in the CC menu."
                    else if (ok > 0) "Loaded 1. Choose it in the CC menu." else null,
                    errors.joinToString(" | ").ifEmpty { null }
                ).joinToString(" ")
                if (auto && ok > 0) dialog.dismiss()
            }
        }
        go = go@{ auto ->
            if (busy) return@go
            val q = input.text.toString().trim().take(200)
            if (q.isEmpty()) { toast("Type a movie or series name"); return@go }
            busy = true
            results = emptyList(); sel.clear(); fill()
            msg.text = "Searching…"
            background({
                val jav = SubSearch.javCode(q)
                var found = SubSearch.findAll(q, lang)
                var note = ""
                // Old app: nothing in the chosen language -> English.
                if (found.first.isEmpty() && lang != "en") {
                    val en = SubSearch.findAll(q, "en")
                    if (en.first.isNotEmpty()) {
                        found = en
                        note = "English results (none found in the chosen language)"
                    }
                }
                Triple(found.first, found.second, note)
            }) { (found, errors, note) ->
                busy = false
                results = found
                fill()
                msg.text = when {
                    found.isNotEmpty() -> note.ifEmpty {
                        "Tap results to select them, then press Download."
                    }
                    else -> "Nothing found. Try a shorter name." +
                        if (errors.isNotEmpty())
                            " " + errors.joinToString(" | ") else ""
                }
                if (auto && found.isNotEmpty()) {
                    sel.clear(); sel.add(0); fill()
                    download(true)
                }
            }
        }
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(pill("‹", false) { dialog.dismiss() },
                LinearLayout.LayoutParams(dp(44), dp(42)))
            addView(input, LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                setMargins(dp(8), 0, dp(8), 0)
            })
            addView(pill("Search", true) { go(false) },
                LinearLayout.LayoutParams(-2, dp(42)))
        }
        val actions = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(pill("Auto", true) {
                if (results.isEmpty()) go(true)
                else { sel.clear(); sel.add(0); fill(); download(true) }
            }, LinearLayout.LayoutParams(0, dp(42), 1f))
            downloadBtn = pill("Download", true) { download(false) }
            addView(downloadBtn, LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                setMargins(dp(8), 0, 0, 0)
            })
        }
        val chipRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        fun fillChips() {
            chipRow.removeAllViews()
            for ((code, name) in langs) {
                chipRow.addView(pill(name, code == lang) {
                    lang = code; fillChips()
                }, LinearLayout.LayoutParams(-2, dp(36)).apply {
                    setMargins(0, 0, dp(6), 0)
                })
            }
        }
        fillChips()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(14), dp(14), dp(14))
            background = sheet()
            addView(header)
            addView(actions, LinearLayout.LayoutParams(-1, -2).apply {
                setMargins(0, dp(8), 0, 0)
            })
            addView(android.widget.HorizontalScrollView(this@PlayerActivity).apply {
                isHorizontalScrollBarEnabled = false
                addView(chipRow)
            }, LinearLayout.LayoutParams(-1, -2).apply {
                setMargins(0, dp(8), 0, 0)
            })
            addView(msg)
            addView(android.widget.ScrollView(this@PlayerActivity).apply {
                addView(resultBox)
            }, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        input.setOnEditorActionListener { _, _, _ -> go(false); true }
        dialog.setContentView(root)
        dialog.setCanceledOnTouchOutside(true)
        try { dialog.show() } catch (e: Exception) { return }
        val dm = resources.displayMetrics
        dialog.window?.apply {
            setBackgroundDrawable(
                android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
            setLayout(minOf(dp(680), (dm.widthPixels * 0.96f).toInt()),
                (dm.heightPixels * 0.92f).toInt())
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                try { setBackgroundBlurRadius(50) } catch (e: Exception) { }
            }
        }
        refreshDownload()
        // Old app: opening with a name searches straight away.
        if (input.text.toString().trim().isNotEmpty()) go(false)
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
        stopGlassLoop()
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
        // Keep playing only in PiP. The old "Keep playing when
        // the screen is off" toggle is removed (Ruposh
        // 2026-12-25): the player page itself keeps the screen
        // on, and a stale background=1 pref must not keep
        // audio playing invisibly after Home/manual lock.
        val inPip = Build.VERSION.SDK_INT >= 26 && isInPictureInPictureMode
        // Finishing back to the mini page: the shared player
        // must keep its play state for the return.
        if (!inPip && !(sharedIntent && isFinishing)) {
            player?.pause()
        }
    }

    override fun onDestroy() {
        try {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } catch (e: Exception) { }
        // ExternalSubs tick re-posts itself every 200 ms forever if
        // not cleared; the wrapped-stats and fallback runnables ride
        // the same handler. Panel dialog would leak its window.
        // Each step guarded: one throw skipped the rest + super.
        try { subs.clear() } catch (e: Exception) { }
        try { ovAnimators.forEach { it.cancel() } } catch (e: Exception) { }
        ovAnimators.clear()
        pipReceiver?.let { try { unregisterReceiver(it) } catch (e: Exception) { } }
        pipReceiver = null
        try { panel?.dismiss() } catch (e: Exception) { }
        panel = null
        try { sleeper.removeCallbacksAndMessages(null) } catch (e: Exception) { }
        try { booster?.release() } catch (e: Exception) { }
        booster = null
        // Hand the player back to the mini page: where it is
        // (server may have switched), exact position, play
        // state. Adopted shared player is NOT released.
        if (sharedIntent) {
            val p = player
            val idx = p?.currentMediaItemIndex ?: -1
            SharedMiniPlayer.returnUrl =
                queueUrls.getOrNull(idx) ?: SharedMiniPlayer.url
            SharedMiniPlayer.returnPosMs =
                p?.currentPosition?.coerceAtLeast(0L) ?: 0L
            SharedMiniPlayer.returnPlaying = p?.isPlaying ?: false
            SharedMiniPlayer.inMain = false
            if (sharedAdopted) {
                SharedMiniPlayer.url = SharedMiniPlayer.returnUrl
            }
        }
        try {
            playerListener?.let { player?.removeListener(it) }
        } catch (e: Exception) { }
        playerListener = null
        try { playerView?.player = null } catch (e: Exception) { }
        if (!sharedAdopted) {
            try { player?.release() } catch (e: Exception) { }
        }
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
            "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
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

    override fun createDataSource(): DataSource = YouTubeRangeDataSource(ScopedDataSource())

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
            // WebView cookies for exactly this stream URL (Verify
            // clearance on CF-gated CDNs): the resolver fetched with
            // them, the player must present the same session or the
            // manifest/segments answer 403. Host-scoped by
            // CookieManager itself; https only.
            var jarCookie: String? = null
            if (merged.keys.none { it.equals("Cookie", true) } &&
                dataSpec.uri.scheme.equals("https", true)) {
                try {
                    jarCookie = android.webkit.CookieManager.getInstance()
                        .getCookie(dataSpec.uri.toString())
                        ?.takeIf { it.isNotBlank() }
                } catch (e: Exception) { }
            }
            val props = LinkedHashMap(filter(dataSpec.uri, merged))
            // Added after filter(): CookieManager already scoped
            // this cookie to this exact URL's host, while filter's
            // credential scope only knows the start/referer hosts
            // and stripped segment-host clearance cookies.
            jarCookie?.let { props["Cookie"] = it }
            val d = DefaultHttpDataSource.Factory()
                .setUserAgent(agent)
                .setAllowCrossProtocolRedirects(true)
                // Media3 defaults (8 s connect / 8 s read) killed
                // slow BD/CDN segment fetches mid-play; old native
                // player waited longer.
                .setConnectTimeoutMs(15000)
                .setReadTimeoutMs(20000)
                .setDefaultRequestProperties(props)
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

        /**
         * Mime type for extensionless adaptive manifests.
         * DefaultMediaSourceFactory infers HLS/DASH only from a
         * .m3u8/.mpd path extension; googlevideo HLS manifests
         * (/api/manifest/hls_variant/...), tokenised CDN playlists
         * and .txt HLS were fed to the progressive extractor and
         * died with a parse error. Path-shape only, never query
         * tokens; a real media extension always wins (null = let
         * ExoPlayer infer as before).
         */
        internal fun mediaMimeType(url: String?): String? {
            if (url.isNullOrBlank()) return null
            val uri = try { Uri.parse(url.trim()) }
                catch (e: Exception) { return null }
            val path = (uri.path ?: "").lowercase()
            val host = uri.host?.lowercase() ?: ""
            if (Regex("""\.(mp4|mkv|webm|m4v|mov|ts|mp3|aac)$""")
                    .containsMatchIn(path)) return null
            // HDPlay4u /range/<token>.js master (+ .html
            // variant) and MLBD mlbd-hls*.workers.dev
            // /(m|hly)/<token> master are HLS playlists with
            // disguised/no extension: without forcing M3U8
            // the progressive extractor parse-failed every
            // such row (Wednesday/Vincenzo found-but-no-play).
            if (Regex("""^/range/[a-z0-9_-]{40,}(\.[a-z0-9]{2,5})?$""")
                    .containsMatchIn(path) ||
                (Regex("""^mlbd-hls(-[a-z0-9]+)?\.[a-z0-9-]+\.workers\.dev$""")
                        .containsMatchIn(host) &&
                    Regex("""^/(m|hly)/[a-z0-9_-]{40,}$""")
                        .containsMatchIn(path))) {
                return androidx.media3.common.MimeTypes.APPLICATION_M3U8
            }
            if (path.endsWith(".m3u8") || path.contains("/hls") ||
                path.contains("hls_") || path.contains("/manifest") ||
                (path.endsWith(".txt") &&
                    Regex("hls|playlist|index|stream")
                        .containsMatchIn(path))) {
                return androidx.media3.common.MimeTypes.APPLICATION_M3U8
            }
            if (path.endsWith(".mpd") || path.contains("/dash")) {
                return androidx.media3.common.MimeTypes.APPLICATION_MPD
            }
            return null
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

/** Online subtitle search via SubtitleCat, like the old app: no
 *  API, so the app reads its web pages (search page, then the page
 *  of one subtitle, then the .srt file). The Worker /subs route
 *  this replaced never went live (it answers the health reply),
 *  so every search came back empty. No API keys in the app. */
internal object SubSearch {
    class Result(val title: String, val page: String, val lang: String,
                 val src: String = "sc", val sub: String = "SubtitleCat",
                 val fileId: Long = 0L, val dlUrl: String = "",
                 val downloads: Int = 0) {
        val key: String get() = when (src) {
            "os" -> "os:$fileId"
            "sd" -> "sd:$dlUrl"
            else -> "sc:$page#$lang"
        }
    }
    private const val SITE = "https://www.subtitlecat.com"
    private val HEADERS = mapOf(
        "User-Agent" to "Mozilla/5.0 (Linux; Android 14; Pixel 8) " +
            "AppleWebKit/537.36 (KHTML, like Gecko) " +
            "Chrome/124.0.0.0 Mobile Safari/537.36",
        "Accept-Language" to "en-US,en;q=0.9")

    private fun dec(t: String): String {
        var out = t.replace("&#39;", "'").replace("&quot;", "\"")
            .replace("&lt;", "<").replace("&gt;", ">")
        out = Regex("&#(\\d+);").replace(out) {
            it.groupValues[1].toIntOrNull()?.toChar()?.toString() ?: it.value
        }
        return out.replace("&amp;", "&")
    }

    /** SubtitleCat hrefs carry raw spaces/brackets; encode only
     *  what a URL cannot hold, never an existing %XX escape. */
    private fun urlOf(href: String): String {
        val abs = if (href.startsWith("http", true)) href
            else SITE + if (href.startsWith("/")) href else "/$href"
        val sb = StringBuilder()
        for (b in abs.toByteArray(Charsets.UTF_8)) {
            val c = b.toInt() and 0xFF
            val ch = c.toChar()
            if (c < 128 && ch !in " \"<>\\^`{|}[]#") sb.append(ch)
            else sb.append('%').append("%02X".format(c))
        }
        return sb.toString()
    }

    private fun get(href: String): String {
        val u = urlOf(href)
        // Only SubtitleCat itself: a page link can never bounce
        // the app to some other host.
        require(u.startsWith("$SITE/", true)) { "Subtitle link is off-site" }
        return try {
            decodeSubs(http(u, HEADERS))
        } catch (e: Exception) {
            // Old app retry: some titles only answer with %20.
            if (e.message?.contains("HTTP 404") == true ||
                e.message?.contains("HTTP 400") == true)
                decodeSubs(http(u.replace("+", "%20"), HEADERS))
            else throw e
        }
    }

    /** JAV code from a title/query, normalised CODE-NUMBER
     *  (FC2PPV-1234567 for FC2). Null when there is no code, so
     *  movie titles keep the normal name search. */
    fun javCode(text: String): String? {
        val t = text.uppercase().trim()
            .trimStart('[', '(', '{', ' ')
        // Anchored/bracketed only: "Fast 10" is not a JAV code.
        Regex("FC2[-_ ]?PPV[-_ ]?(\\d{5,8})").find(t)?.let {
            if (it.range.first <= 1) return "FC2PPV-" + it.groupValues[1]
        }
        // Dash/underscore form, bracketed form, or space form with
        // exactly 3 digits: "Fast 10", "IT 2017", "Episode 12"
        // are titles, not codes (deep recheck 2026-12-25).
        val m = Regex("^([A-Z]{2,7})[-_](\\d{2,6})\\b").find(t)
            ?: Regex("^([A-Z]{2,7}) (\\d{3})\\b").find(t)
            ?: Regex("\\[([A-Z]{2,7})[-_ ](\\d{2,6})\\]").find(t)
            ?: Regex("^([A-Z]{3,7})(\\d{3,6})\\b").find(t)
            ?: return null
        val letters = m.groupValues[1]
        val digits = m.groupValues[2]
        // Stream labels / title words that look like codes, and
        // year-like numbers, are not JAV codes.
        if (letters in setOf("HD", "SD", "FHD", "UHD", "HDR", "WEB",
                "DL", "EP", "SRT", "MP4", "MKV", "AAC", "HEVC",
                "FAST", "EPISODE", "SEASON", "PART", "CHAPTER",
                "MOVIE", "IT", "THE", "AND", "VOL", "VOLUME",
                "DISC", "DVD", "BLURAY", "TRAILER", "TEASER")) return null
        if (digits.length == 4 && digits.toInt() in 1900..2099)
            return null
        return letters + "-" + m.groupValues[2].trimStart('0')
            .ifEmpty { m.groupValues[2] }
    }

    /** JAV subtitle by code only (old app): SubtitleCat carries
     *  code-named .srt files (live 2026-12-25: SSIS-816 10 rows,
     *  SNIS-281, FC2PPV-4899219). Variants in order: CODE-NUM,
     *  FANZA padded (ssis00816), no-dash. Exact-code rows only,
     *  honest empty when the code has no subtitle. Other
     *  subtitle sites answer 403/401 to the app, so they are
     *  not seated as dead sources. */
    fun findJav(code: String, language: String): List<Result> {
        val letters = code.substringBefore('-')
        val number = code.substringAfter('-')
        val variants = listOf(code,
            letters.lowercase() + number.padStart(5, '0'),
            letters + number).distinct()
        val flat = (letters + number).uppercase()
        val padded = (letters + number.padStart(5, '0')).uppercase()
        val seen = mutableSetOf<String>()
        val out = mutableListOf<Result>()
        for (v in variants) {
            val rows = try { searchOnce(v, language, 0, 0) }
                catch (_: Exception) { emptyList() }
            for (r in rows) {
                val t = r.title.uppercase().replace(Regex("[^A-Z0-9]"), "")
                if (flat !in t && padded !in t) continue
                if (seen.add(r.page)) out.add(r)
            }
            if (out.isNotEmpty()) break
        }
        // English/ENG and whisper rows first, site order inside.
        return out.withIndex().sortedWith(
            compareByDescending<IndexedValue<Result>> { iv ->
                val t = iv.value.title.lowercase()
                (if ("eng" in t) 2 else 0) +
                    (if ("whisper" in t) 1 else 0) +
                    (if (".ja" in t || " ja" in t) 1 else 0)
            }.thenBy { it.index }).map { it.value }.take(50)
    }

    fun find(query: String, language: String): List<Result> {
        // Season/episode in the query ("Show S01 E02") narrows the
        // results like the old app; the search itself uses the name.
        val epRx = Regex(
            "\\bS(?:eason)?\\s*(\\d{1,2})[\\s,._-]*(?:E|Ep|Episode)\\s*(\\d{1,3})\\b" +
                "|\\b(\\d{1,2})x(\\d{1,3})\\b", RegexOption.IGNORE_CASE)
        val m = epRx.find(query)
        val season = m?.let {
            (it.groupValues[1].ifEmpty { it.groupValues[3] }).toIntOrNull() ?: 0
        } ?: 0
        val episode = m?.let {
            (it.groupValues[2].ifEmpty { it.groupValues[4] }).toIntOrNull() ?: 0
        } ?: 0
        var q = (if (m != null) query.replace(epRx, " ") else query)
            .replace(Regex("\\s+"), " ").trim().ifEmpty { query.trim() }
        var found = searchOnce(q, language, season, episode)
        // Old app: a long name with no hit retries shorter.
        var tries = 0
        while (found.isEmpty() && tries < 2 && q.contains(' ')) {
            q = q.substringBeforeLast(' ').trim()
            if (q.isEmpty()) break
            found = searchOnce(q, language, season, episode)
            tries++
        }
        return found
    }

    private fun searchOnce(q: String, language: String,
                           season: Int, episode: Int): List<Result> {
        val enc = java.net.URLEncoder.encode(q, "UTF-8").replace("+", "%20")
        val html = get("$SITE/index.php?search=$enc")
        val out = mutableListOf<Result>()
        val seen = mutableSetOf<String>()
        val re = Regex("<a href=\"(subs/[^\"]+\\.html)\">([^<]*)</a>")
        for (hit in re.findAll(html)) {
            if (out.size >= 150) break
            val path = dec(hit.groupValues[1])
            if (!seen.add(path)) continue
            out.add(Result(dec(hit.groupValues[2]).trim().ifEmpty { "?" }
                .take(160), "$SITE/$path", language))
        }
        var rows = out
        if (html.contains("Latest subtitles", true)) {
            // No real hit: the site shows its latest list instead.
            // Keep only rows sharing a word with the query (old app).
            val words = q.lowercase().split(Regex("[^a-z0-9]+"))
                .filter { it.length > 2 }
            rows = rows.filter { r ->
                val t = r.title.lowercase().replace(Regex("[._-]+"), " ")
                words.any { it in t }
            }.toMutableList()
        }
        if (season > 0 && episode > 0) {
            val ep = Regex(
                "(s0*$season[\\s._-]*e0*$episode" +
                    "|season[\\s._-]*0*$season[\\s._-]*episode[\\s._-]*0*$episode)(?!\\d)",
                RegexOption.IGNORE_CASE)
            val only = rows.filter { ep.containsMatchIn(it.title) }
            if (only.isNotEmpty()) rows = only.toMutableList()
        }
        // Rank like the old app: words shared with the query first,
        // site order kept inside equal scores.
        val words = q.lowercase().split(Regex("[^a-z0-9]+"))
            .filter { it.length > 2 }
        return rows.withIndex().sortedWith(
            compareByDescending<IndexedValue<Result>> { iv ->
                val t = iv.value.title.lowercase()
                words.count { it in t } * 3
            }.thenBy { it.index }).map { it.value }.take(50)
    }

    // Old app sources, all three: OpenSubtitles + Subdl +
    // SubtitleCat. The first two need API keys: old app had
    // them built in, new app must not (Ruposh 2026-12-23), so
    // they go through the onair-ai Worker /subs2 route with
    // keys in Worker secrets (worker snippet staged beside
    // this file). SubtitleCat stays direct, no key.
    private const val WORKER = "https://onair-ai.tausif01729.workers.dev"

    private fun worker(body: JSONObject): JSONObject {
        val text = decodeSubs(http("$WORKER/subs2",
            mapOf("User-Agent" to "Onair v1.0"), body.toString()))
        return JSONObject(text)
    }

    private fun findOs(q: String, lang: String,
                       season: Int, episode: Int): List<Result> {
        val j = worker(JSONObject().put("src", "os").put("q", q)
            .put("lang", lang).put("season", season)
            .put("episode", episode))
        val data = j.optJSONArray("data") ?: return emptyList()
        val out = mutableListOf<Result>()
        for (i in 0 until data.length()) {
            val d = data.optJSONObject(i) ?: continue
            val a = d.optJSONObject("attributes") ?: continue
            val f = a.optJSONArray("files")?.optJSONObject(0) ?: continue
            val fid = f.optLong("file_id")
            if (fid == 0L) continue
            val fd = a.optJSONObject("feature_details")
            val dl = a.optInt("download_count")
            val sub = listOfNotNull("OpenSubtitles",
                a.optString("language").ifEmpty { null },
                fd?.optString("title")?.ifEmpty { null }?.let {
                    it + (fd.optInt("year").takeIf { y -> y > 0 }
                        ?.let { y -> " ($y)" } ?: "")
                },
                if (dl > 0) "$dl↓" else null).joinToString(" · ")
            out.add(Result(
                a.optString("release").ifEmpty {
                    f.optString("file_name").ifEmpty {
                        fd?.optString("title") ?: "?"
                    }
                }.take(160), "", lang, "os", sub, fid, "", dl))
        }
        return out
    }

    private fun findSd(q: String, lang: String,
                       season: Int, episode: Int): List<Result> {
        val j = worker(JSONObject().put("src", "sd").put("q", q)
            .put("lang", lang).put("season", season)
            .put("episode", episode))
        if (j.optBoolean("status", true) == false) {
            val err = j.optString("error").ifEmpty { j.optString("message") }
            if (Regex("can't find|not found|no subtitle",
                    RegexOption.IGNORE_CASE).containsMatchIn(err))
                return emptyList()
            throw java.io.IOException("Subdl: $err")
        }
        val subs = j.optJSONArray("subtitles") ?: return emptyList()
        val out = mutableListOf<Result>()
        for (i in 0 until subs.length()) {
            val x = subs.optJSONObject(i) ?: continue
            val url = x.optString("url")
            if (url.isEmpty()) continue
            val sub = listOfNotNull("Subdl",
                x.optString("name").takeIf {
                    it.isNotEmpty() && it != x.optString("release_name")
                },
                if (x.optInt("season") > 0 && x.optInt("episode") > 0)
                    "S${x.optInt("season")}E${x.optInt("episode")}" else null,
                if (x.optBoolean("hi")) "HI" else null)
                .joinToString(" · ")
            out.add(Result(
                x.optString("release_name").ifEmpty {
                    x.optString("name").ifEmpty { "?" }
                }.take(160), "", lang, "sd", sub, 0L,
                "https://dl.subdl.com$url"))
        }
        return out
    }

    /** Old sbTry + sbRank: all sources in parallel, one source
     *  failing never hides the others, ranked by shared words,
     *  season/episode, popularity. JAV code: SubtitleCat code
     *  rows plus OpenSubtitles/Subdl code search. */
    fun findAll(query: String, language: String):
            Pair<List<Result>, List<String>> {
        val jav = javCode(query)
        val epRx = Regex(
            "\\bS(?:eason)?\\s*(\\d{1,2})[\\s,._-]*(?:E|Ep|Episode)\\s*(\\d{1,3})\\b" +
                "|\\b(\\d{1,2})x(\\d{1,3})\\b", RegexOption.IGNORE_CASE)
        val m = if (jav == null) epRx.find(query) else null
        val season = m?.let {
            (it.groupValues[1].ifEmpty { it.groupValues[3] })
                .toIntOrNull() ?: 0
        } ?: 0
        val episode = m?.let {
            (it.groupValues[2].ifEmpty { it.groupValues[4] })
                .toIntOrNull() ?: 0
        } ?: 0
        val q = jav ?: (if (m != null) query.replace(epRx, " ") else query)
            .replace(Regex("\\s+"), " ").trim().ifEmpty { query.trim() }
        val errors = java.util.Collections.synchronizedList(
            mutableListOf<String>())
        val found = java.util.Collections.synchronizedList(
            mutableListOf<Result>())
        fun leg(name: String, work: () -> List<Result>): Thread =
            kotlin.concurrent.thread {
                try { found.addAll(work()) }
                catch (e: Exception) {
                    errors.add("$name: ${e.message ?: "failed"}")
                }
            }
        val threads = listOf(
            leg("OpenSubtitles") { findOs(q, language, season, episode) },
            leg("Subdl") { findSd(q, language, season, episode) },
            leg("SubtitleCat") {
                if (jav != null) findJav(jav, language)
                else find(query, language).map {
                    Result(it.title, it.page, it.lang, "sc",
                        "SubtitleCat · Editor's Choice")
                }
            })
        threads.forEach { it.join(45_000) }
        val words = q.lowercase().split(Regex("[^a-z0-9]+"))
            .filter { it.length > 2 }
        val ep = if (season > 0 && episode > 0) Regex(
            "(s0*$season[\\s._-]*e0*$episode" +
                "|season[\\s._-]*0*$season[\\s._-]*episode[\\s._-]*0*$episode)(?!\\d)",
            RegexOption.IGNORE_CASE) else null
        val ranked = synchronized(found) { found.toList() }.withIndex().sortedWith(
            compareByDescending<IndexedValue<Result>> { iv ->
                val t = iv.value.title.lowercase()
                words.count { it in t } * 3 +
                    (if (ep?.containsMatchIn(iv.value.title) == true) 4 else 0) +
                    kotlin.math.log10(iv.value.downloads + 1.0) +
                    (if (iv.value.src == "os") 0.5 else 0.0)
            }.thenBy { it.index }).map { it.value }.take(80)
        return ranked to synchronized(errors) { errors.toList() }
    }

    fun download(r: Result): String {
        if (r.src == "os") {
            val j = worker(JSONObject().put("src", "osdl")
                .put("file_id", r.fileId))
            val link = j.optString("link")
            require(link.startsWith("https://")) {
                "OpenSubtitles: " + j.optString("message")
                    .ifEmpty { "no download link" }
            }
            val text = decodeSubs(http(link,
                mapOf("User-Agent" to "Onair v1.0")))
            require("-->" in text) { "OpenSubtitles: file is not a subtitle" }
            return text
        }
        if (r.src == "sd") {
            require(r.dlUrl.startsWith("https://dl.subdl.com/")) {
                "Subdl: off-site link"
            }
            val text = decodeSubs(http(r.dlUrl))
            require("-->" in text) { "Subdl: file is not a subtitle" }
            return text
        }
        val html = get(r.page)
        val all = mutableMapOf<String, String>()
        val re = Regex("id=\"download_([^\"]+)\"[^>]*?href=\"([^\"]+)\"")
        for (hit in re.findAll(html))
            all[hit.groupValues[1].lowercase()] = dec(hit.groupValues[2])
        // Chosen language first; English, then any file, like the
        // old app, so a pick never dead-ends on a missing language.
        var href = all[r.lang.lowercase()] ?: all["en"]
            ?: all.values.firstOrNull() ?: ""
        if (href.isEmpty()) {
            val orig = Regex(
                "translate_from_server_folder\\('[^']*',\\s*'([^']+-orig\\.srt)',\\s*'([^']+)'\\)")
                .find(html)
            if (orig != null) href = orig.groupValues[2] + orig.groupValues[1]
        }
        require(href.isNotEmpty()) { "SubtitleCat: no downloadable file" }
        val text = get(href)
        require("-->" in text) { "SubtitleCat: file is not a subtitle" }
        return text
    }
}

/** Draws a loaded subtitle file over the video, so the stream never restarts. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class ExternalSubs(val screen: Activity, val player: () -> ExoPlayer?, val view: () -> androidx.media3.ui.SubtitleView?) {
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
                view()?.setCues(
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
            view()?.setCues(emptyList())
        } catch (e: Exception) { }
        lines = emptyList()
        translated = false
        translatedTarget = ""
        translatedIdx.clear()
        offset = 0
        shown = null
    }

    /**
     * Free any-language subtitle translation. subtitlestranslator.com
     * has no server API: its upload page echoes the .srt into a
     * Google Translate widget and the browser translates it. This
     * calls that same Google engine directly, in batches, so the
     * current subtitle translates in place and playback never
     * stops. No API key in the app. Lines are joined with a marker
     * the engine preserves; a batch whose marker count comes back
     * wrong is retried line by line, never shifted onto wrong cues.
     * Sends from what is playing now, then wraps to the beginning.
     * Repeated lines come from an in-memory cache.
     */
    fun translate(target: String = "bn", label: String = "") {
        val name = label.ifEmpty {
            if (target == "ja") "Japanese" else if (target == "bn") "Bangla" else target
        }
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
        val source = all.map { it.text.replace("@@@", " ") }
        translatedTarget = target
        translating = true
        toast("Translating to $name…")
        kotlin.concurrent.thread {
            val cache = mutableMapOf<String, String>()
            var done = translatedIdx.size
            var quarterShown = 0
            // One request carries many cues: keep the joined text
            // modest so the free endpoint answers fast and whole.
            val order = (all.indices.drop(start) + all.indices.take(start))
                .filter { it !in translatedIdx }
            val batches = mutableListOf<List<Int>>()
            var cur = mutableListOf<Int>()
            var curChars = 0
            for (i in order) {
                val len = source[i].length + 5
                if (cur.isNotEmpty() && (cur.size >= 40 || curChars + len > 1800)) {
                    batches.add(cur); cur = mutableListOf(); curChars = 0
                }
                cur.add(i); curChars += len
            }
            if (cur.isNotEmpty()) batches.add(cur)
            for (batch in batches) {
                if (run != generation) return@thread // a newer run owns `translating`
                val todo = batch.filter { source[it] !in cache }
                var failure: Exception? = null
                // One retry: a single hiccup must not abandon the
                // rest of the film untranslated.
                for (attempt in 0..1) {
                    if (todo.isEmpty()) break
                    try {
                        val got = gtx(todo.map { source[it] }, target)
                        todo.forEachIndexed { i, n -> cache[source[n]] = got[i] }
                        failure = null
                        break
                    } catch (e: Exception) {
                        failure = e
                        if (attempt == 0) Thread.sleep(1500)
                    }
                }
                if (todo.isNotEmpty() && todo.any { cache[source[it]].isNullOrBlank() }) {
                    screen.runOnUiThread {
                        if (run == generation) toast(
                            "Translation থেমে গেল: ${failure?.message ?: "answer আসেনি"} — " +
                                "original subtitle-ই রইল, আবার চেষ্টা করুন",
                            long = true)
                    }
                    if (run == generation) translating = false
                    return@thread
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
                    else "$name subtitle $done/${all.size} lines",
                    long = true)
            }
        }
    }

    /** One free-engine request for a batch of cues. The marker
     *  between cues survives translation; if its count ever comes
     *  back wrong, fall back to one request per cue rather than
     *  risk putting a translation on the wrong timestamp. */
    private fun gtx(texts: List<String>, target: String): List<String> {
        fun ask(text: String): String {
            val q = java.net.URLEncoder.encode(text, "UTF-8")
            val url = "https://translate.googleapis.com/translate_a/single" +
                "?client=gtx&sl=auto&tl=$target&dt=t&q=$q"
            val root = JSONArray(String(http(url, mapOf(
                "User-Agent" to "Mozilla/5.0 (Linux; Android 13) " +
                    "AppleWebKit/537.36 (KHTML, like Gecko) " +
                    "Chrome/120.0.0.0 Mobile Safari/537.36"))))
            val segs = root.optJSONArray(0)
                ?: throw java.io.IOException("empty answer")
            val out = StringBuilder()
            for (i in 0 until segs.length()) {
                out.append(segs.optJSONArray(i)?.optString(0) ?: "")
            }
            return out.toString()
        }
        if (texts.size == 1) {
            // One oversize cue: translate it in pieces at spaces,
            // a single huge GET would be refused whole.
            val text = texts[0]
            if (text.length <= 1800) return listOf(ask(text).trim())
            val out = StringBuilder()
            var rest = text
            while (rest.isNotEmpty()) {
                var cut = minOf(1800, rest.length)
                if (cut < rest.length) {
                    val space = rest.lastIndexOf(' ', cut)
                    if (space > 400) cut = space
                }
                if (out.isNotEmpty()) out.append(' ')
                out.append(ask(rest.substring(0, cut)).trim())
                rest = rest.substring(cut).trim()
            }
            return listOf(out.toString())
        }
        val parts = ask(texts.joinToString("\n@@@\n")).split("@@@")
        if (parts.size == texts.size) return parts.map { it.trim() }
        return texts.map { ask(it).trim() }
    }
}

/** Line-icon drawable: paths are on a 24x24 grid, drawn natively (no assets). */
internal class IconDrawable(
    private val parts: List<Pair<android.graphics.Path, Int>>,
    private val px: Int,
    private val tint: Int
) : android.graphics.drawable.Drawable() {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private var alphaValue = 255

    override fun getIntrinsicWidth() = px
    override fun getIntrinsicHeight() = px

    override fun draw(canvas: android.graphics.Canvas) {
        val b = bounds
        val s = minOf(b.width(), b.height()) / 24f
        canvas.save()
        canvas.translate(b.left + (b.width() - 24f * s) / 2f, b.top + (b.height() - 24f * s) / 2f)
        canvas.scale(s, s)
        paint.color = tint
        paint.alpha = alphaValue * Color.alpha(tint) / 255
        for ((path, mode) in parts) {
            // mode: 0 stroke, 1 fill, 2 dashed stroke, 3 fill + stroke
            if (mode == 1 || mode == 3) {
                paint.style = Paint.Style.FILL
                paint.pathEffect = null
                canvas.drawPath(path, paint)
            }
            if (mode != 1) {
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = 1.9f
                paint.pathEffect = if (mode == 2) android.graphics.DashPathEffect(floatArrayOf(2f, 3f), 0f) else null
                canvas.drawPath(path, paint)
            }
        }
        canvas.restore()
    }

    override fun setAlpha(alpha: Int) { alphaValue = alpha }
    override fun setColorFilter(colorFilter: android.graphics.ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity() = android.graphics.PixelFormat.TRANSLUCENT
}

/** Exact icon shapes from the old app (Onair 2.0 index.html). Modes: 0 stroke, 1 fill, 2 dashed, 3 fill+stroke. */
private val OLD_ICONS: Map<String, List<Pair<String, Int>>> = mapOf(
        "vol" to listOf("M4 9.5v5h3.5L12 19V5L7.5 9.5z" to 0, "M15.5 9a4 4 0 0 1 0 6M18 6.5a8 8 0 0 1 0 11" to 0),
        "mute" to listOf("M4 9.5v5h3.5L12 19V5L7.5 9.5z" to 0, "M16 9.5l5 5M21 9.5l-5 5" to 0),
        "last" to listOf("M3 12a9 9 0 1 0 3-6.7" to 0, "M3 4v5h5" to 0, "M12 8v4l3 2" to 0),
        "src" to listOf("M4 6h16M4 12h16M4 18h10" to 0),
        "aud" to listOf("m5 8 6 6" to 0, "m4 14 6-6 2-3" to 0, "M2 5h12" to 0, "M7 2h1" to 0, "m22 22-5-10-5 10" to 0, "M14 18h6" to 0),
        "cc" to listOf("M6 5H18A3 3 0 0 1 21 8V16A3 3 0 0 1 18 19H6A3 3 0 0 1 3 16V8A3 3 0 0 1 6 5z" to 0, "M10 10.5a2.5 2.5 0 1 0 0 3M17 10.5a2.5 2.5 0 1 0 0 3" to 0),
        "slp" to listOf("M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z" to 0),
        "enh" to listOf("M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z" to 0, "M19 16l.8 2.2L22 19l-2.2.8L19 22l-.8-2.2L16 19l2.2-.8z" to 0),
        "mir" to listOf("M12 3v18" to 2, "M8 7L3 17h5z" to 0, "M16 7l5 10h-5z" to 0),
        "loop" to listOf("m17 2 4 4-4 4" to 0, "M3 11v-1a4 4 0 0 1 4-4h14" to 0, "m7 22-4-4 4-4" to 0, "M21 13v1a4 4 0 0 1-4 4H3" to 0),
        "pip" to listOf("M5 5H19A2 2 0 0 1 21 7V17A2 2 0 0 1 19 19H5A2 2 0 0 1 3 17V7A2 2 0 0 1 5 5z" to 0, "M13 11H18A1 1 0 0 1 19 12V15A1 1 0 0 1 18 16H13A1 1 0 0 1 12 15V12A1 1 0 0 1 13 11z" to 3),
        "fs" to listOf("M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5" to 0),
        "lock" to listOf("M7 11H17A2 2 0 0 1 19 13V18A2 2 0 0 1 17 20H7A2 2 0 0 1 5 18V13A2 2 0 0 1 7 11z" to 0, "M8 11V8a4 4 0 0 1 8 0v3" to 0),
        "more" to listOf("M4.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z" to 1, "M10.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z" to 1, "M16.3 12a1.7 1.7 0 1 0 3.4 0a1.7 1.7 0 1 0 -3.4 0z" to 1),
        "opt" to listOf("M4 13a8 8 0 1 0 16 0a8 8 0 1 0 -16 0z" to 0, "M12 13l3-3M9 3h6" to 0),
        "qual" to listOf("M4 7h10M18 7h2M4 17h2M10 17h10" to 0, "M14 7a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z" to 0, "M6 17a2 2 0 1 0 4 0a2 2 0 1 0 -4 0z" to 0),
        "asp" to listOf("M5 6H19A2 2 0 0 1 21 8V16A2 2 0 0 1 19 18H5A2 2 0 0 1 3 16V8A2 2 0 0 1 5 6z" to 0, "M7 10V8h2M17 14v2h-2" to 0),
        "info" to listOf("M3.5 12a8.5 8.5 0 1 0 17 0a8.5 8.5 0 1 0 -17 0z" to 0, "M12 11v5.5M12 7.8v.4" to 0),
        "prev" to listOf("M6 5H6.4A1 1 0 0 1 7.4 6V18A1 1 0 0 1 6.4 19H6A1 1 0 0 1 5 18V6A1 1 0 0 1 6 5z" to 1, "M19 5.5v13L9.5 12z" to 1),
        "next" to listOf("M5 5.5v13L14.5 12z" to 1, "M17.6 5H18A1 1 0 0 1 19 6V18A1 1 0 0 1 18 19H17.6A1 1 0 0 1 16.6 18V6A1 1 0 0 1 17.6 5z" to 1),
        "play" to listOf("M8 5v14l11-7z" to 1),
        "pause" to listOf("M7.2 5H8.8A1.2 1.2 0 0 1 10 6.2V17.8A1.2 1.2 0 0 1 8.8 19H7.2A1.2 1.2 0 0 1 6 17.8V6.2A1.2 1.2 0 0 1 7.2 5z" to 1, "M15.2 5H16.8A1.2 1.2 0 0 1 18 6.2V17.8A1.2 1.2 0 0 1 16.8 19H15.2A1.2 1.2 0 0 1 14 17.8V6.2A1.2 1.2 0 0 1 15.2 5z" to 1)
)

// Old app sharpen shader (Android 13+), run by the system on the finished picture.
private const val ENH_AGSL = """
uniform shader img;
uniform float uCon;
uniform float uSat;
uniform float uSharp;
uniform float uRad;
half4 main(float2 p) {
  float4 c = float4(img.eval(p));
  float3 n = float3(img.eval(p + float2(0.0, uRad)).rgb);
  float3 s = float3(img.eval(p - float2(0.0, uRad)).rgb);
  float3 e = float3(img.eval(p + float2(uRad, 0.0)).rgb);
  float3 w = float3(img.eval(p - float2(uRad, 0.0)).rgb);
  float3 blur = (n + s + e + w) * 0.25;
  float3 d = clamp(c.rgb - blur, float3(-0.15), float3(0.15));
  float3 o = c.rgb + d * uSharp;
  o = (o - float3(0.5)) * uCon + float3(0.5);
  float l = dot(o, float3(0.2126, 0.7152, 0.0722));
  o = float3(l) + (o - float3(l)) * uSat;
  o = clamp(o, float3(0.0), float3(1.0));
  return half4(half3(o), half(c.a));
}
"""
