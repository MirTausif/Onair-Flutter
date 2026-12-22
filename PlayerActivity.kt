package com.onair.tv

import android.app.Activity
import android.app.AlertDialog
import android.app.PictureInPictureParams
import android.content.Context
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
import android.widget.HorizontalScrollView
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
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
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
    private var wasReady = false
    private val sleeper = Handler(Looper.getMainLooper())
    private val sleep = Runnable { finish() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val urls = intent.getStringArrayListExtra("urls")
        val names = intent.getStringArrayListExtra("names")
        if (urls.isNullOrEmpty() || names == null) {
            finish()
            return
        }
        val settings = getSharedPreferences("onair", Context.MODE_PRIVATE)
        val agent = settings.getString("userAgent", null)?.takeIf { it.isNotBlank() }
            ?: "Mozilla/5.0 (Linux; Android 13) Chrome/120 Mobile Safari/537.36"
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent(agent)
            .setAllowCrossProtocolRedirects(true)
        val p = ExoPlayer.Builder(this)
            .setMediaSourceFactory(DefaultMediaSourceFactory(DefaultDataSource.Factory(this, http)))
            .build()
        player = p
        if (settings.getString("boost", null) == "1") {
            try {
                val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
                val session = audio.generateAudioSessionId()
                p.audioSessionId = session
                booster = android.media.audiofx.LoudnessEnhancer(session).apply {
                    setTargetGain(800) // +8 dB
                    enabled = true
                }
            } catch (e: Exception) {
                Toast.makeText(this, "এই ফোনে volume boost চালু হলো না", Toast.LENGTH_SHORT).show()
            }
        }
        settings.getString("referer", null)?.takeIf { it.startsWith("http") }?.let {
            http.setDefaultRequestProperties(mapOf("Referer" to it))
        }
        val chosen = settings.getString("quality", null)?.toIntOrNull()
        // Data saver never goes above 480p.
        val limit = if (settings.getString("dataSaver", null) == "1") minOf(chosen ?: 480, 480) else chosen
        limit?.let {
            p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                .setMaxVideoSize(Int.MAX_VALUE, it).build()
        }
        val view = layoutInflater.inflate(R.layout.player_view, null) as PlayerView
        view.setShowNextButton(true)
        view.setShowPreviousButton(true)
        view.setShowBuffering(PlayerView.SHOW_BUFFERING_ALWAYS)
        view.player = p
        playerView = view
        view.subtitleView?.apply {
            fun faded(hex: String, alpha: Int): Int {
                val base = Color.parseColor(hex)
                return Color.argb(alpha, Color.red(base), Color.green(base), Color.blue(base))
            }
            val color = faded(settings.getString("subColor", null) ?: "#FFFFFF",
                settings.getString("subAlpha", null)?.toIntOrNull() ?: 255)
            val window = faded(settings.getString("subWin", null) ?: "#000000",
                settings.getString("subWinA", null)?.toIntOrNull() ?: 0)
            val back = Color.argb(settings.getString("subBg", null)?.toIntOrNull() ?: 0, 0, 0, 0)
            val edge = when (settings.getString("subEdge", null)) {
                "0" -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_NONE
                "1" -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_OUTLINE
                else -> androidx.media3.ui.CaptionStyleCompat.EDGE_TYPE_DROP_SHADOW
            }
            setApplyEmbeddedStyles(false)
            setStyle(androidx.media3.ui.CaptionStyleCompat(color, back, window, edge, Color.BLACK,
                when (settings.getString("subFont", null)) {
                    "1" -> android.graphics.Typeface.SANS_SERIF
                    "2" -> android.graphics.Typeface.SERIF
                    "3" -> android.graphics.Typeface.MONOSPACE
                    else -> null
                }))
            setFractionalTextSize(androidx.media3.ui.SubtitleView.DEFAULT_TEXT_SIZE_FRACTION *
                (settings.getString("subSize", null)?.toFloatOrNull() ?: 1f))
        }
        val start = settings.getString("aspect", null)?.toIntOrNull() ?: 0
        view.resizeMode = when (start) {
            1 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
            2 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
            else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
        }
        ratio = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9).getOrElse(start) { 0f }
        val row = LinearLayout(this)
        bar = row
        fun button(text: String, action: () -> Unit) {
            row.addView(glass(text, action).also { icon(it, text) }, LinearLayout.LayoutParams(-2, -2).apply {
                setMargins(dp(4), dp(4), dp(4), dp(4))
            })
        }
        button("Quality") { pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto") }
        button("Audio") { pick(C.TRACK_TYPE_AUDIO, "Audio", "Auto") }
        button("Subtitle") { pick(C.TRACK_TYPE_TEXT, "Subtitle", "Off") }
        button("Aspect") {
            val labels = listOf("Original / Fit", "Stretch", "Crop to fill", "1:1", "4:3", "16:9", "21:9")
            val ratios = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9)
            choose("Aspect ratio", labels) {
                view.resizeMode = when (it) {
                    1 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
                    2 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
                    else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
                }
                ratio = ratios[it]
                applyRatio(p.videoSize)
            }
        }
        button("Mute") {
            p.volume = if (p.volume > 0f) 0f else 1f
            toast(if (p.volume > 0f) "Sound on" else "Muted")
        }
        button("Mirror") {
            val surface = view.videoSurfaceView ?: return@button
            surface.scaleX = -surface.scaleX
        }
        button("Enhance") {
            choose("Quality enhancer (colour and contrast)", listOf("Off", "Low", "Medium", "High")) {
                enhance(it)
            }
        }
        if (Build.VERSION.SDK_INT >= 26) button("PiP") {
            try {
                enterPictureInPictureMode(PictureInPictureParams.Builder().build())
            } catch (e: Exception) {
                Toast.makeText(this, "এই ফোনে PiP চালু করা যায়নি", Toast.LENGTH_SHORT).show()
            }
        }
        val night = View(this).apply {
            setBackgroundColor(Color.argb(140, 0, 0, 0))
            visibility = View.GONE
        }
        val scroll = HorizontalScrollView(this).apply { addView(row) }
        // Glass top bar: back, channel name, then the buttons.
        val name = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 17f
            maxLines = 1
            setPadding(dp(12), 0, dp(12), 0)
            text = names.getOrNull(intent.getIntExtra("index", 0)) ?: ""
        }
        heading = name
        val head = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(glass("‹") { finish() })
            addView(name)
        }
        val top = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(8), dp(12), 0)
            addView(head)
            addView(scroll)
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
                shield.visibility = View.GONE
                view.useController = true
                view.showController()
            }
        }, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))

        button("Last channel") {
            if (last >= 0 && last < p.mediaItemCount) p.seekToDefaultPosition(last)
            else toast("আগের কোনো channel নেই")
        }
        button("Speed") {
            if (p.isCurrentMediaItemLive) toast("Live stream-এ speed বদলানো যায় না")
            else {
                val speeds = floatArrayOf(0.5f, 1f, 1.25f, 1.5f, 1.75f, 2f, 3f, 4f)
                choose("Playback speed", speeds.map { "${it}x" }) { p.setPlaybackSpeed(speeds[it]) }
            }
        }
        button("Sleep") {
            val minutes = intArrayOf(0, 15, 30, 60, 90)
            choose("Sleep timer", minutes.map { if (it == 0) "Off" else "$it minutes" }) {
                sleeper.removeCallbacks(sleep)
                if (minutes[it] > 0) sleeper.postDelayed(sleep, minutes[it] * 60_000L)
            }
        }
        button("Night") {
            night.visibility = if (night.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        }
        button("Repeat") {
            val on = p.repeatMode != Player.REPEAT_MODE_ONE
            p.repeatMode = if (on) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
            toast(if (on) "Repeat on" else "Repeat off")
        }
        button("Lock") {
            locked = true
            view.useController = false
            top.visibility = View.GONE
            shield.visibility = View.VISIBLE
        }
        button("Info") { info() }

        val root = FrameLayout(this)
        root.addView(view)
        root.addView(night)
        root.addView(top, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))
        root.addView(shield)
        setContentView(root)
        view.setControllerVisibilityListener(PlayerView.ControllerVisibilityListener {
            top.visibility = if (locked) View.GONE else it
        })
        current = intent.getIntExtra("index", 0)
        p.addListener(object : Player.Listener {
            // PlayerView resets the shape for every new video size.
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (ratio > 0f) applyRatio(videoSize)
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_BUFFERING && wasReady) stalls++
                if (playbackState == Player.STATE_READY) wasReady = true
            }

            override fun onPlayerError(error: PlaybackException) {
                Toast.makeText(this@PlayerActivity, "চ্যানেলটি চলছে না: ${error.errorCodeName}", Toast.LENGTH_LONG).show()
            }

            override fun onMediaItemTransition(item: MediaItem?, reason: Int) {
                if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT) return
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
                }
                Toast.makeText(this@PlayerActivity, item?.mediaMetadata?.title ?: "", Toast.LENGTH_SHORT).show()
                // A track chosen for one channel does not apply to the next.
                p.trackSelectionParameters = p.trackSelectionParameters.buildUpon().clearOverrides().build()
                p.prepare()
            }
        })
        p.setMediaItems(urls.mapIndexed { i, u ->
            MediaItem.Builder().setUri(u)
                .setMediaMetadata(MediaMetadata.Builder().setTitle(names[i]).build())
                .build()
        }, intent.getIntExtra("index", 0), 0L)
        p.prepare()
        p.playWhenReady = true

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
                    val name = p.currentMediaItem?.mediaMetadata?.title?.toString() ?: "Unknown"
                    val day = java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).format(java.util.Date())
                    val all = try {
                        org.json.JSONObject(settings.getString("wrapped", null) ?: "{}")
                    } catch (e: org.json.JSONException) { org.json.JSONObject() }
                    val today = all.optJSONObject(day) ?: org.json.JSONObject()
                    val old = today.optJSONArray(name)
                    today.put(name, org.json.JSONArray()
                        .put((old?.optLong(0) ?: 0L) + 10L)
                        .put((old?.optLong(1) ?: 0L) + used))
                    all.put(day, today)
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
        "Info" to "M12 3 18 5 21 12 18 19 12 21 6 19 3 12 6 5 12 3 M12 11 12 17 M12 7 12 8",
    )

    /** Shows an icon instead of the word; the word stays for screen readers. */
    private fun icon(button: Button, label: String) {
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
        button.setPadding(dp(13), 0, dp(13), 0)
        if (Build.VERSION.SDK_INT >= 26) button.tooltipText = label
    }

    /** Translucent pill with a bright rim, matching the app's glass look. */
    private fun glass(label: String, action: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setTextColor(Color.WHITE)
        minWidth = dp(48)
        minimumWidth = dp(48)
        setPadding(dp(14), 0, dp(14), 0)
        background = GradientDrawable().apply {
            cornerRadius = dp(24).toFloat()
            setColor(Color.argb(110, 20, 20, 24))
            setStroke(dp(1), Color.argb(120, 232, 236, 255))
        }
        setOnClickListener { action() }
    }

    private fun applyRatio(size: VideoSize) {
        val frame = playerView?.findViewById<AspectRatioFrameLayout>(androidx.media3.ui.R.id.exo_content_frame) ?: return
        val own = if (size.height > 0) size.width * size.pixelWidthHeightRatio / size.height else 0f
        frame.setAspectRatio(if (ratio > 0f) ratio else own)
    }

    private fun enhance(level: Int) {
        val surface = playerView?.videoSurfaceView as? TextureView ?: return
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

    private fun choose(title: String, labels: List<String>, picked: (Int) -> Unit) {
        AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle(title)
            .setItems(labels.toTypedArray()) { _, n -> picked(n) }
            .show()
    }

    private fun info() {
        val p = player ?: return
        val v = p.videoFormat
        val a = p.audioFormat
        val buffer = p.totalBufferedDuration / 1000
        val speed = androidx.media3.exoplayer.upstream.DefaultBandwidthMeter.getSingletonInstance(this).bitrateEstimate
        val dropped = p.videoDecoderCounters?.droppedBufferCount ?: 0
        // Health is a simple estimate from what the player can measure.
        var score = 100 - minOf(30, stalls * 10) - minOf(20, dropped / 10)
        score -= if (buffer < 2) 30 else if (buffer < 5) 10 else 0
        if (v != null && v.bitrate > 0 && speed < v.bitrate * 1.2) score -= 20
        score = score.coerceIn(0, 100)
        val word = if (score >= 85) "Excellent" else if (score >= 65) "Good" else "Weak"
        val lines = listOf(
            "Stream health (estimate): $word $score/100",
            "Stopped to buffer: $stalls",
            "Network speed (estimate): ${speed / 1000} kbps",
            "Video size: " + if (v != null && v.width > 0) "${v.width}×${v.height}" else "Not reported",
            "Frame rate: " + if (v != null && v.frameRate > 0) "${v.frameRate} fps" else "Not reported",
            "Video codec: " + (v?.codecs ?: "Not reported"),
            "Audio codec: " + (a?.codecs ?: "Not reported"),
            "Bitrate: " + if (v != null && v.bitrate > 0) "${v.bitrate / 1000} kbps" else "Not reported",
            "Buffer ahead: ${p.totalBufferedDuration / 1000} s",
            "Dropped frames: ${p.videoDecoderCounters?.droppedBufferCount ?: 0}")
        AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle("Stream info")
            .setMessage(lines.joinToString("\n"))
            .show()
    }

    /** Keeps "Recently watched" right when the channel is changed inside the player. */
    private fun remember(url: String, name: String) {
        val prefs = getSharedPreferences("onair", Context.MODE_PRIVATE)
        val old = try {
            JSONArray(prefs.getString("recent", null) ?: "[]")
        } catch (e: org.json.JSONException) {
            JSONArray()
        }
        var item = JSONObject().put("n", name).put("u", url).put("g", "").put("c", "").put("l", "")
        val rest = mutableListOf<JSONObject>()
        for (i in 0 until old.length()) {
            val o = old.getJSONObject(i)
            if (o.optString("u") == url) item = o else rest.add(o)
        }
        prefs.edit().putString("recent", JSONArray(listOf(item) + rest.take(19)).toString()).apply()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (locked) toast("আগে Unlock করুন") else finish()
    }

    /** Lists only the tracks this stream really has. */
    private fun pick(type: Int, title: String, first: String) {
        val p = player ?: return
        val labels = mutableListOf(first)
        val choices = mutableListOf<TrackSelectionOverride>()
        for (group in p.currentTracks.groups) {
            if (group.type != type) continue
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                val f = group.getTrackFormat(i)
                labels.add(
                    if (type == C.TRACK_TYPE_VIDEO && f.height > 0) "${f.height}p"
                    else f.label ?: f.language ?: "Track ${choices.size + 1}")
                choices.add(TrackSelectionOverride(group.mediaTrackGroup, i))
            }
        }
        AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle(title)
            .setItems(labels.toTypedArray()) { _, n ->
                val b = p.trackSelectionParameters.buildUpon()
                    .clearOverridesOfType(type)
                    .setTrackTypeDisabled(type, type == C.TRACK_TYPE_TEXT && n == 0)
                if (n > 0) b.setOverrideForType(choices[n - 1])
                p.trackSelectionParameters = b.build()
            }
            .show()
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(inPip, config)
        playerView?.useController = !inPip
        if (inPip) bar?.visibility = View.GONE
    }

    @Suppress("DEPRECATION")
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_FULLSCREEN or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
    }

    override fun onStop() {
        super.onStop()
        val screenOff = !(getSystemService(Context.POWER_SERVICE) as android.os.PowerManager).isInteractive
        val keep = getSharedPreferences("onair", Context.MODE_PRIVATE).getString("background", null) == "1"
        if (!(keep && screenOff)) player?.pause()
    }

    override fun onDestroy() {
        sleeper.removeCallbacks(sleep)
        booster?.release()
        booster = null
        player?.release()
        player = null
        super.onDestroy()
    }
}
