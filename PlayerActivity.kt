package com.onair.tv

import android.app.Activity
import android.app.AlertDialog
import android.app.PictureInPictureParams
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
    private var bar: LinearLayout? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val urls = intent.getStringArrayListExtra("urls")
        val names = intent.getStringArrayListExtra("names")
        if (urls.isNullOrEmpty() || names == null) {
            finish()
            return
        }
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent("Mozilla/5.0 (Linux; Android 13) Chrome/120 Mobile Safari/537.36")
            .setAllowCrossProtocolRedirects(true)
        val p = ExoPlayer.Builder(this)
            .setMediaSourceFactory(DefaultMediaSourceFactory(DefaultDataSource.Factory(this, http)))
            .build()
        player = p
        val view = PlayerView(this)
        view.setShowNextButton(true)
        view.setShowPreviousButton(true)
        view.setShowBuffering(PlayerView.SHOW_BUFFERING_ALWAYS)
        view.player = p
        playerView = view
        val row = LinearLayout(this)
        bar = row
        fun button(text: String, action: () -> Unit) {
            row.addView(Button(this).apply {
                this.text = text
                setOnClickListener { action() }
            })
        }
        button("Quality") { pick(C.TRACK_TYPE_VIDEO, "Quality", "Auto") }
        button("Audio") { pick(C.TRACK_TYPE_AUDIO, "Audio", "Auto") }
        button("Subtitle") { pick(C.TRACK_TYPE_TEXT, "Subtitle", "Off") }
        button("Aspect") {
            view.resizeMode = when (view.resizeMode) {
                AspectRatioFrameLayout.RESIZE_MODE_FIT -> AspectRatioFrameLayout.RESIZE_MODE_FILL
                AspectRatioFrameLayout.RESIZE_MODE_FILL -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
                else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
            }
        }
        if (Build.VERSION.SDK_INT >= 26) button("PiP") {
            try {
                enterPictureInPictureMode(PictureInPictureParams.Builder().build())
            } catch (e: Exception) {
                Toast.makeText(this, "এই ফোনে PiP চালু করা যায়নি", Toast.LENGTH_SHORT).show()
            }
        }
        val root = FrameLayout(this)
        root.addView(view)
        root.addView(row, FrameLayout.LayoutParams(-2, -2, Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        setContentView(root)
        view.setControllerVisibilityListener(PlayerView.ControllerVisibilityListener { row.visibility = it })
        p.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                Toast.makeText(this@PlayerActivity, "চ্যানেলটি চলছে না: ${error.errorCodeName}", Toast.LENGTH_LONG).show()
            }

            override fun onMediaItemTransition(item: MediaItem?, reason: Int) {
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
        player?.pause()
    }

    override fun onDestroy() {
        player?.release()
        player = null
        super.onDestroy()
    }
}
