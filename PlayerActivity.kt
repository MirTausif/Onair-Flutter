package com.onair.tv

import android.content.Intent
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
    private val sleep = Runnable { panel?.dismiss(); finish() }
    private var panel: android.app.Dialog? = null
    private val subs = ExternalSubs(this, { player }, { playerView })
    private var errorBox: android.widget.LinearLayout? = null
    private var errorText: TextView? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= 28) window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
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
            1, 7 -> AspectRatioFrameLayout.RESIZE_MODE_FILL
            2, 8 -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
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
        button("Subtitle") {
            choose("Subtitles", listOf("Tracks in this stream", "Load .srt / .vtt file", "Search online",
                "Translate to Bangla", "Show 0.5s earlier", "Show 0.5s later", "Off")) {
                when (it) {
                    0 -> { subs.clear(); pick(C.TRACK_TYPE_TEXT, "Subtitle", "Off") }
                    1 -> startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT)
                        .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), 41)
                    2 -> searchSubs()
                    3 -> subs.translate()
                    4 -> subs.shift(-500)
                    5 -> subs.shift(500)
                    else -> {
                        subs.clear()
                        p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
                    }
                }
            }
        }
        var aspect = start
        button("Aspect") {
            val labels = listOf("Original / Fit", "Stretch", "Fill (crop to fill)", "1:1", "4:3", "16:9", "21:9",
                "Smart stretch (cut black borders)", "Crop (zoomed)")
            val ratios = floatArrayOf(0f, 0f, 0f, 1f, 4f / 3, 16f / 9, 21f / 9, 0f, 0f)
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
        val top = FrameLayout(this).apply {
            addView(head, FrameLayout.LayoutParams(-1, -2, Gravity.TOP).apply {
                setMargins(dp(16), dp(10), dp(16), 0)
            })
            scroll.isHorizontalScrollBarEnabled = false
            addView(scroll, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply {
                setMargins(dp(24), 0, dp(24), dp(82))
            })
        }
        view.findViewById<View>(androidx.media3.ui.R.id.exo_settings)?.visibility = View.GONE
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
                val speeds = floatArrayOf(0.25f, 0.5f, 1f, 1.25f, 1.5f, 1.75f, 2f, 3f, 4f)
                val slider = android.widget.SeekBar(this).apply {
                    max = 15
                    progress = (p.playbackParameters.speed * 4).toInt() - 1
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
        button("Sleep") {
            val minutes = intArrayOf(0, 15, 30, 45, 60, 90)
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
                addView(glass("Try again") { errorBox?.visibility = View.GONE; p.prepare(); p.play() })
                addView(glass("Next channel") { errorBox?.visibility = View.GONE; p.seekToNextMediaItem(); p.prepare(); p.play() })
            })
        }
        errorBox = box
        errorText = message
        root.addView(box, FrameLayout.LayoutParams(dp(360), -2, Gravity.CENTER))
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
                if (playbackState == Player.STATE_READY) {
                    wasReady = true
                    errorBox?.visibility = View.GONE
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                val http = (error.cause as? androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException)?.responseCode
                val why = when {
                    http != null -> "Server সাড়া দিয়েছে HTTP $http। লিংকটি বন্ধ বা অনুমতি নেই।"
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED -> "Stream server-এ পৌঁছানো যাচ্ছে না। Internet দেখুন।"
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT -> "Stream সময়মতো সাড়া দেয়নি।"
                    error.errorCode / 1000 == 4 -> "এই ফোন stream-টি decode করতে পারছে না।"
                    else -> "Stream চালানো গেল না।"
                }
                errorText?.text = "$why\n${error.errorCodeName}"
                errorBox?.visibility = View.VISIBLE
            }

            override fun onMediaItemTransition(item: MediaItem?, reason: Int) {
                if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT) return
                subs.clear()
                errorBox?.visibility = View.GONE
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
        minWidth = dp(42)
        minimumWidth = dp(42)
        minHeight = dp(40)
        minimumHeight = dp(40)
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

    private fun sheet() = GradientDrawable().apply {
        cornerRadius = dp(22).toFloat()
        setColor(Color.argb(215, 18, 18, 22))
        setStroke(dp(1), Color.argb(90, 232, 236, 255))
    }

    private fun label(value: String, size: Float) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
        setPadding(dp(4), dp(3), dp(4), dp(6))
    }

    /** Glass panel on the right side, like the old player. */
    private fun side(title: String, fill: (android.widget.LinearLayout, android.app.Dialog) -> Unit): android.app.Dialog {
        panel?.dismiss()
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
        dialog.show()
        dialog.window?.setLayout(dp(290), -2)
        dialog.window?.decorView?.systemUiVisibility = window.decorView.systemUiVisibility
        dialog.window?.clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
        panel = dialog
        return dialog
    }

    private fun choose(title: String, labels: List<String>, selected: Int = -1, header: View? = null, picked: (Int) -> Unit) {
        side(title) { list, dialog ->
            header?.let { list.addView(it) }
            labels.forEachIndexed { i, value ->
                list.addView(glass(if (i == selected) "✓  $value" else value) { dialog.dismiss(); picked(i) },
                    LinearLayout.LayoutParams(-1, -2).apply { setMargins(0, dp(3), 0, dp(3)) })
            }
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
                    "Audio codec: " + (a?.codecs ?: none)).joinToString("\n")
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
        val frame = (playerView?.videoSurfaceView as? TextureView)?.getBitmap(160, 90) ?: return
        fun dark(c: Int) = Color.red(c) + Color.green(c) + Color.blue(c) < 48
        var x = 0
        while (x < 40 && (0 until 90).all { dark(frame.getPixel(x, it)) && dark(frame.getPixel(159 - x, it)) }) x++
        var y = 0
        while (y < 22 && (0 until 160).all { dark(frame.getPixel(it, y)) && dark(frame.getPixel(it, 89 - y)) }) y++
        frame.recycle()
        // A fully dark frame says nothing about borders.
        if (x >= 40 || y >= 22) return
        zoom(160f / (160 - 2 * x), 90f / (90 - 2 * y))
    }

    override fun onActivityResult(request: Int, result: Int, data: Intent?) {
        super.onActivityResult(request, result, data)
        player?.play()
        val uri = data?.data ?: return
        if (request != 41 || result != RESULT_OK) return
        try {
            val bytes = contentResolver.openInputStream(uri)!!.use { readLimited(it) }
            subs.load(String(bytes, Charsets.UTF_8))
        } catch (e: Exception) {
            toast("Subtitle file পড়া গেল না")
        }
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
        dialog.show()
    }

    private fun pickLanguage(query: String) {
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
                runOnUiThread { if (!isDestroyed) done(value) }
            } catch (e: Exception) {
                runOnUiThread { if (!isDestroyed) toast("হলো না: ${e.message}") }
            }
        }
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
        val on = p.currentTracks.groups.filter { it.type == type }
        val current = p.trackSelectionParameters.overrides.values
        var selected = choices.indexOfFirst { it in current } + 1
        if (type == C.TRACK_TYPE_TEXT && on.none { it.isSelected }) selected = 0
        choose(title, labels, selected) { n ->
            val b = p.trackSelectionParameters.buildUpon()
                .clearOverridesOfType(type)
                .setTrackTypeDisabled(type, type == C.TRACK_TYPE_TEXT && n == 0)
            if (n > 0) b.setOverrideForType(choices[n - 1])
            p.trackSelectionParameters = b.build()
        }
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(inPip, config)
        playerView?.useController = !inPip
        if (inPip) bar?.visibility = View.GONE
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
    val c = java.net.URL(url).openConnection() as java.net.HttpURLConnection
    c.connectTimeout = 15000
    c.readTimeout = 60000
    headers.forEach { (k, v) -> c.setRequestProperty(k, v) }
    if (body != null) {
        c.doOutput = true
        c.setRequestProperty("Content-Type", "application/json")
        c.outputStream.use { it.write(body.toByteArray()) }
    }
    try {
        require(c.responseCode == 200) { "HTTP ${c.responseCode}" }
        return c.inputStream.use { readLimited(it) }
    } finally {
        c.disconnect()
    }
}

/** Online search on the same two services the old app used. */
private object SubSearch {
    class Result(val title: String, val fileId: Int = 0, val zip: String = "")
    private const val OS = "https://api.opensubtitles.com/api/v1"
    private val headers = mapOf("Api-Key" to "vFZ9RG8wTp9TmYRUehZqQ0ThrlaSU5lJ", "User-Agent" to "Onair v1.0", "Accept" to "application/json")

    fun find(query: String, language: String): List<Result> {
        val q = java.net.URLEncoder.encode(query.lowercase(), "UTF-8")
        val found = mutableListOf<Result>()
        var failure: Exception? = null
        try {
            val data = JSONObject(String(http("$OS/subtitles?languages=$language&query=$q", headers))).getJSONArray("data")
            for (i in 0 until minOf(data.length(), 25)) {
                val a = data.getJSONObject(i).getJSONObject("attributes")
                val file = a.optJSONArray("files")?.optJSONObject(0) ?: continue
                found.add(Result("OS · " + a.optString("release"), fileId = file.getInt("file_id")))
            }
        } catch (e: Exception) { failure = e }
        try {
            val url = "https://api.subdl.com/api/v1/subtitles?api_key=subdl_Eb1olQYtZVJF05KiO_px5NXz60jQa3Z8la3Qx8KAV_g&film_name=$q&languages=${language.uppercase()}"
            val data = JSONObject(String(http(url))).optJSONArray("subtitles") ?: JSONArray()
            for (i in 0 until minOf(data.length(), 25)) {
                val a = data.getJSONObject(i)
                found.add(Result("Subdl · " + a.optString("release_name"), zip = "https://dl.subdl.com" + a.getString("url")))
            }
        } catch (e: Exception) { failure = e }
        if (found.isEmpty()) failure?.let { throw it }
        return found
    }

    fun download(r: Result): String {
        if (r.zip.isEmpty()) {
            val link = JSONObject(String(http("$OS/download", headers, JSONObject().put("file_id", r.fileId).toString()))).getString("link")
            return String(http(link, mapOf("User-Agent" to "Onair v1.0")))
        }
        java.util.zip.ZipInputStream(http(r.zip).inputStream()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val name = entry.name.lowercase()
                if (name.endsWith(".srt") || name.endsWith(".vtt")) return String(readLimited(zip))
            }
        }
        error("No .srt file inside")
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
    private val handler = Handler(Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            val at = (player()?.currentPosition ?: 0) - offset
            val text = lines.firstOrNull { at >= it.from && at <= it.to }?.text ?: ""
            if (text != shown) {
                shown = text
                view()?.subtitleView?.setCues(
                    if (text.isEmpty()) emptyList() else listOf(androidx.media3.common.text.Cue.Builder().setText(text).build()))
            }
            handler.postDelayed(this, 200)
        }
    }

    fun load(source: String) {
        val time = Regex("(?:(\\d+):)?(\\d\\d):(\\d\\d)[,.](\\d{3})")
        fun ms(m: MatchResult) = m.groupValues.drop(1).map { it.toLongOrNull() ?: 0L }
            .let { (h, min, s, part) -> ((h * 60 + min) * 60 + s) * 1000 + part }
        val parsed = source.removePrefix("\uFEFF").replace("\r", "").split(Regex("\n\\s*\n")).mapNotNull { block ->
            val rows = block.trim().lines()
            val at = rows.indexOfFirst { "-->" in it }
            if (at < 0) return@mapNotNull null
            val times = time.findAll(rows[at]).toList()
            if (times.size < 2) return@mapNotNull null
            val text = rows.drop(at + 1).joinToString("\n").replace(Regex("<[^>]*>|\\{[^}]*\\}"), "")
            Line(ms(times[0]), ms(times[1]), text)
        }
        if (parsed.isEmpty()) {
            Toast.makeText(screen, "Subtitle পড়া গেল না", Toast.LENGTH_SHORT).show()
            return
        }
        clear()
        lines = parsed
        player()?.let {
            it.trackSelectionParameters = it.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
        }
        tick.run()
        Toast.makeText(screen, "Subtitle: ${parsed.size} lines", Toast.LENGTH_SHORT).show()
    }

    fun shift(ms: Long) { offset += ms }

    fun clear() {
        generation++
        handler.removeCallbacks(tick)
        if (lines.isNotEmpty()) view()?.subtitleView?.setCues(emptyList())
        lines = emptyList()
        offset = 0
        shown = null
    }

    /** Sends 40 lines at a time, starting from what is playing now. */
    fun translate() {
        if (lines.isEmpty()) {
            Toast.makeText(screen, "আগে subtitle file নিন বা search করুন", Toast.LENGTH_SHORT).show()
            return
        }
        val all = lines
        val run = ++generation
        val now = (player()?.currentPosition ?: 0) - offset
        val start = all.indexOfFirst { it.to >= now }.coerceAtLeast(0)
        val source = all.map { it.text }
        Toast.makeText(screen, "Translating…", Toast.LENGTH_SHORT).show()
        kotlin.concurrent.thread {
            for (batch in (all.indices.drop(start) + all.indices.take(start)).chunked(40)) {
                if (run != generation) return@thread
                try {
                    val body = JSONObject().put("lines", JSONArray(batch.map { source[it] }))
                    val answer = JSONObject(String(http("https://onair-ai.tausif01729.workers.dev/subtr", body = body.toString())))
                        .getJSONArray("lines")
                    screen.runOnUiThread {
                        if (run == generation) batch.forEachIndexed { i, n ->
                            all[n].text = answer.optString(i, all[n].text)
                        }
                    }
                } catch (e: Exception) {
                    screen.runOnUiThread { Toast.makeText(screen, "Translation থেমে গেল: ${e.message}", Toast.LENGTH_LONG).show() }
                    return@thread
                }
            }
        }
    }
}
