package com.onair.tv

// Onair Music Part 6 (Ruposh 2026-12-31): background +
// screen-off playback. Foreground service (mediaPlayback type)
// + MediaSession + notification/lock-screen controls + audio
// focus + headset/Bluetooth media buttons. Dart talks to it
// through MusicChannel (see MusicChannel.kt); state goes back
// over the EventChannel so the mini player / Now Playing stay
// in sync even after the app was backgrounded.
//
// Ruposh upload: place beside MainActivity.kt
// (android/app/src/main/kotlin/com/onair/tv/), add the
// manifest entries from AndroidManifest-music.xml, and call
// MusicChannel.register(flutterEngine, this) in MainActivity.

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.MediaPlayer
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import java.net.URL
import kotlin.concurrent.thread

class MusicService : Service() {
    companion object {
        const val ACTION_PLAY = "com.onair.tv.music.PLAY"
        const val ACTION_PAUSE = "com.onair.tv.music.PAUSE"
        const val ACTION_RESUME = "com.onair.tv.music.RESUME"
        const val ACTION_NEXT = "com.onair.tv.music.NEXT"
        const val ACTION_PREV = "com.onair.tv.music.PREV"
        const val ACTION_STOP = "com.onair.tv.music.STOP"
        const val ACTION_SEEK = "com.onair.tv.music.SEEK"
        private const val CHANNEL_ID = "onair_music"
        private const val NOTIF_ID = 4206
        // Set by MusicChannel; sends state maps to Dart.
        var eventSink: ((Map<String, Any?>) -> Unit)? = null
    }

    private var player: MediaPlayer? = null
    private lateinit var session: MediaSession
    private lateinit var audioManager: AudioManager
    private var focusRequest: AudioFocusRequest? = null
    private var title = ""; private var artist = ""
    private var album = ""; private var cover = ""
    private var loading = false
    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            emitState()
            if (player?.isPlaying == true) handler.postDelayed(this, 500)
        }
    }
    // Headphones unplugged / Bluetooth disconnect: pause.
    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            if (i.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) pause()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(NotificationChannel(
            CHANNEL_ID, "Music", NotificationManager.IMPORTANCE_LOW))
        session = MediaSession(this, "OnairMusic").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() = resume()
                override fun onPause() = pause()
                override fun onSkipToNext() {
                    eventSink?.invoke(mapOf("type" to "next"))
                }
                override fun onSkipToPrevious() {
                    eventSink?.invoke(mapOf("type" to "previous"))
                }
                override fun onSeekTo(pos: Long) = seek(pos)
                override fun onStop() = stopAll()
            })
            isActive = true
        }
        registerReceiver(noisy,
            IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
    }

    override fun onStartCommand(intent: Intent?, flags: Int,
                                startId: Int): Int {
        when (intent?.action) {
            ACTION_PLAY -> play(
                intent.getStringExtra("url") ?: "",
                intent.getStringExtra("title") ?: "",
                intent.getStringExtra("artist") ?: "",
                intent.getStringExtra("album") ?: "",
                intent.getStringExtra("cover") ?: "",
                @Suppress("UNCHECKED_CAST")
                (intent.getSerializableExtra("headers")
                    as? HashMap<String, String>) ?: hashMapOf())
            ACTION_PAUSE -> pause()
            ACTION_RESUME -> resume()
            ACTION_NEXT -> eventSink?.invoke(mapOf("type" to "next"))
            ACTION_PREV ->
                eventSink?.invoke(mapOf("type" to "previous"))
            ACTION_SEEK -> seek(intent.getLongExtra("ms", 0))
            ACTION_STOP -> stopAll()
        }
        return START_STICKY
    }

    private fun requestFocus(): Boolean {
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
        focusRequest = AudioFocusRequest.Builder(
            AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(attrs)
            .setOnAudioFocusChangeListener { change ->
                when (change) {
                    AudioManager.AUDIOFOCUS_LOSS,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> pause()
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK ->
                        player?.setVolume(0.3f, 0.3f)
                    AudioManager.AUDIOFOCUS_GAIN -> {
                        player?.setVolume(1f, 1f); resume()
                    }
                }
            }.build()
        return audioManager.requestAudioFocus(focusRequest!!) ==
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun play(url: String, t: String, ar: String, al: String,
                     cv: String, headers: Map<String, String>) {
        if (url.isEmpty()) return
        title = t; artist = ar; album = al; cover = cv
        requestFocus()
        loading = true
        startForeground(NOTIF_ID, buildNotification(false),
            if (Build.VERSION.SDK_INT >= 29)
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            else 0)
        player?.release()
        player = MediaPlayer().apply {
            setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build())
            setWakeMode(applicationContext,
                android.os.PowerManager.PARTIAL_WAKE_LOCK)
            setDataSource(applicationContext, Uri.parse(url), headers)
            setOnPreparedListener {
                loading = false; it.start()
                updateSession(); refreshNotification(); emitState()
                handler.removeCallbacks(ticker); handler.post(ticker)
            }
            setOnCompletionListener {
                emitState()
                eventSink?.invoke(mapOf("type" to "completed"))
            }
            setOnErrorListener { _, what, extra ->
                loading = false
                eventSink?.invoke(mapOf("type" to "error",
                    "message" to "player $what/$extra"))
                emitState(); true
            }
            prepareAsync()
        }
        updateSession(); emitState()
    }

    private fun pause() {
        player?.let { if (it.isPlaying) it.pause() }
        handler.removeCallbacks(ticker)
        updateSession(); refreshNotification(); emitState()
    }

    private fun resume() {
        requestFocus()
        player?.start()
        handler.removeCallbacks(ticker); handler.post(ticker)
        updateSession(); refreshNotification(); emitState()
    }

    private fun seek(ms: Long) {
        player?.seekTo(ms.toInt()); emitState()
    }

    private fun stopAll() {
        handler.removeCallbacks(ticker)
        player?.release(); player = null
        session.isActive = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun emitState() {
        val p = player
        eventSink?.invoke(mapOf(
            "type" to "state",
            "playing" to (p?.isPlaying == true),
            "loading" to loading,
            "position" to (p?.currentPosition ?: 0),
            "duration" to (p?.duration?.coerceAtLeast(0) ?: 0),
        ))
    }

    private fun updateSession() {
        val playing = player?.isPlaying == true
        session.setMetadata(MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, album)
            .putLong(MediaMetadata.METADATA_KEY_DURATION,
                (player?.duration?.coerceAtLeast(0) ?: 0).toLong())
            .build())
        session.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY or
                PlaybackState.ACTION_PAUSE or
                PlaybackState.ACTION_SKIP_TO_NEXT or
                PlaybackState.ACTION_SKIP_TO_PREVIOUS or
                PlaybackState.ACTION_SEEK_TO or
                PlaybackState.ACTION_STOP)
            .setState(
                if (playing) PlaybackState.STATE_PLAYING
                else PlaybackState.STATE_PAUSED,
                (player?.currentPosition ?: 0).toLong(), 1f)
            .build())
        // Cover art for lock screen, off the main thread.
        if (cover.isNotEmpty()) thread {
            try {
                val bmp = BitmapFactory.decodeStream(
                    URL(cover).openStream())
                if (bmp != null) handler.post {
                    session.setMetadata(MediaMetadata.Builder(
                        session.controller.metadata)
                        .putBitmap(
                            MediaMetadata.METADATA_KEY_ALBUM_ART, bmp)
                        .build())
                    refreshNotification(bmp)
                }
            } catch (_: Exception) { /* art is optional */ }
        }
    }

    private fun action(action: String, icon: Int, label: String):
            Notification.Action {
        val pi = PendingIntent.getService(this, action.hashCode(),
            Intent(this, MusicService::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE)
        return Notification.Action.Builder(icon, label, pi).build()
    }

    private fun buildNotification(playing: Boolean,
                                  art: android.graphics.Bitmap? = null):
            Notification {
        val open = PendingIntent.getActivity(this, 0,
            packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE)
        val b = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(title.ifEmpty { "Onair Music" })
            .setContentText(artist)
            .setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(playing)
            .addAction(action(ACTION_PREV,
                android.R.drawable.ic_media_previous, "Previous"))
            .addAction(action(
                if (playing) ACTION_PAUSE else ACTION_RESUME,
                if (playing) android.R.drawable.ic_media_pause
                else android.R.drawable.ic_media_play,
                if (playing) "Pause" else "Play"))
            .addAction(action(ACTION_NEXT,
                android.R.drawable.ic_media_next, "Next"))
            .setStyle(Notification.MediaStyle()
                .setMediaSession(session.sessionToken)
                .setShowActionsInCompactView(0, 1, 2))
        if (art != null) b.setLargeIcon(art)
        return b.build()
    }

    private fun refreshNotification(
            art: android.graphics.Bitmap? = null) {
        val nm = getSystemService(NOTIFICATION_SERVICE)
            as NotificationManager
        nm.notify(NOTIF_ID,
            buildNotification(player?.isPlaying == true, art))
    }

    override fun onDestroy() {
        handler.removeCallbacks(ticker)
        try { unregisterReceiver(noisy) } catch (_: Exception) {}
        player?.release(); player = null
        session.release()
        focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
        super.onDestroy()
    }
}
