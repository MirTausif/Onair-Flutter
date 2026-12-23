package com.onair.tv

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.net.wifi.WifiManager
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat

/*
 * Keeps downloads alive in the background and shows one progress notification.
 * Started and stopped automatically by [Downloads]. No UI here.
 */
class DownloadService : Service() {

    companion object {
        const val CH_PROGRESS = "onair_dl_progress"
        const val CH_DONE = "onair_dl_done"
        private const val NID = 7002
        private const val A_PAUSE = "com.onair.tv.DL_PAUSE_ALL"

        @Volatile private var instance: DownloadService? = null
        @Volatile private var lastFgFailMs = 0L

        fun channels(ctx: Context) {
            if (Build.VERSION.SDK_INT < 26) return
            try { channelsInner(ctx) } catch (_: Throwable) { }
        }

        private fun channelsInner(ctx: Context) {
            val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE)
                as? NotificationManager ?: return
            if (nm.getNotificationChannel(CH_PROGRESS) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(CH_PROGRESS, "Downloads in progress", NotificationManager.IMPORTANCE_LOW).apply {
                        setShowBadge(false)
                    }
                )
            }
            if (nm.getNotificationChannel(CH_DONE) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(CH_DONE, "Finished downloads", NotificationManager.IMPORTANCE_DEFAULT)
                )
            }
        }

        /** Start the service (main thread). Safe to call many times. */
        fun start(ctx: Context) {
            if (instance != null) { refresh(); return }
            // Back off after a refused foreground start (background
            // restriction / dataSync quota): the 500 ms ticker retry
            // must not churn service create/destroy twice a second.
            if (System.currentTimeMillis() - lastFgFailMs < 30_000L) return
            try {
                val i = Intent(ctx, DownloadService::class.java)
                if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
            } catch (_: Throwable) { lastFgFailMs = System.currentTimeMillis() }
        }

        fun stop(ctx: Context) {
            try { ctx.stopService(Intent(ctx, DownloadService::class.java)) } catch (_: Throwable) {}
        }

        /** Update the notification text and progress. */
        fun refresh() {
            val s = instance ?: return
            // Locks carry a timeout (below); re-arm only if expired so
            // a >6 h download keeps CPU/Wi-Fi while the ticker runs,
            // but a stopped/waiting-only queue never re-acquires them.
            s.lockOn()
            try {
                val nm = s.getSystemService(Context.NOTIFICATION_SERVICE)
                    as? NotificationManager ?: return
                nm.notify(NID, s.build())
            } catch (_: Throwable) {}
        }
    }

    private var wake: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null
    private var wifiUntilMs = 0L // WifiLock has no timed acquire; cap it manually

    /**
     * Keeps the CPU and Wi-Fi awake so downloads continue with the
     * screen off. Both locks time out after 6 h -- the wifi lock used
     * to have no timeout at all, so a WAITING_WIFI-only queue held
     * CPU+Wi-Fi awake indefinitely. refresh() re-arms an expired lock
     * only while downloads are actually ticking.
     */
    @Suppress("DEPRECATION")
    private fun lockOn() {
        try {
            if (wake?.isHeld != true) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                if (pm != null) wake = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "onair:download").apply {
                    setReferenceCounted(false)
                    acquire(6 * 60 * 60 * 1000L)
                }
            }
        } catch (_: Throwable) {}
        try {
            // Expired wifi lock: drop it first; the acquire below
            // re-arms only because lockOn() was called again.
            if (wifi?.isHeld == true && System.currentTimeMillis() > wifiUntilMs) {
                try { wifi?.release() } catch (_: Throwable) {}
                wifi = null
            }
            if (wifi?.isHeld != true) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                if (wm != null) wifi = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "onair:download").apply {
                    setReferenceCounted(false)
                    acquire() // WifiLock.acquire() takes no timeout (unlike WakeLock)
                    wifiUntilMs = System.currentTimeMillis() + 6 * 60 * 60 * 1000L
                }
            }
        } catch (_: Throwable) {}
    }

    private fun lockOff() {
        try { wake?.let { if (it.isHeld) it.release() } } catch (_: Throwable) {}
        try { wifi?.let { if (it.isHeld) it.release() } } catch (_: Throwable) {}
        wake = null; wifi = null; wifiUntilMs = 0L
    }

    private fun build(): Notification {
        channels(this)
        val sm = Downloads.summary()
        val title = when {
            sm.count == 0 -> "Onair downloads"
            sm.count == 1 -> sm.first
            else -> "${sm.count} downloads"
        }
        val speed = if (sm.speed > 0) Downloads.size(sm.speed) + "/s" else ""
        val text = when {
            sm.count == 0 -> "Waiting..."
            sm.percent >= 0 -> "${sm.percent}%" + (if (speed.isNotEmpty()) " · $speed" else "")
            else -> if (speed.isNotEmpty()) speed else "Downloading..."
        }
        val open = packageManager.getLaunchIntentForPackage(packageName)
        val pi = if (open != null)
            PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        else null
        // getForegroundService on O+: if the service was killed,
        // a plain getService tap is a background service start
        // (refused/crash on Android 12+); onStartCommand always
        // calls startForeground first, so the FGS contract holds.
        val pauseIntent = Intent(this, DownloadService::class.java).setAction(A_PAUSE)
        val pauseFlags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val pause = if (Build.VERSION.SDK_INT >= 26)
            PendingIntent.getForegroundService(this, 1, pauseIntent, pauseFlags)
        else PendingIntent.getService(this, 1, pauseIntent, pauseFlags)
        // Lock screen shows only the generic public version: the
        // real file name (often an adult title) stays behind unlock.
        val pub = NotificationCompat.Builder(this, CH_PROGRESS)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("Onair download")
            .setContentText("Downloading...")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .build()
        val b = NotificationCompat.Builder(this, CH_PROGRESS)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(title)
            .setContentText(text)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(pub)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .addAction(0, "Pause all", pause)
        if (pi != null) b.setContentIntent(pi)
        if (sm.percent >= 0) b.setProgress(100, sm.percent, false) else b.setProgress(0, 0, true)
        return b.build()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        instance = this
        // startForeground must happen right away, or Android kills
        // the app -- so even a build() failure must still produce a
        // notification to foreground with, never skip the call.
        val n = try { build() } catch (_: Throwable) {
            try { channels(this) } catch (_: Throwable) {}
            NotificationCompat.Builder(this, CH_PROGRESS)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle("Onair downloads")
                .setOngoing(true)
                .build()
        }
        try {
            if (Build.VERSION.SDK_INT >= 29) startForeground(NID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            else startForeground(NID, n)
        } catch (_: Throwable) {
            // Foreground contract refused (background start / quota):
            // do not linger as a non-foreground service holding
            // wake/wifi locks until the system kills it. Downloads
            // keep running in-process; the ticker retries start()
            // after the backoff, e.g. once the app is foreground.
            lastFgFailMs = System.currentTimeMillis()
            // A Pause-all tap must still pause even when the
            // foreground start for it was refused.
            if (intent?.action == A_PAUSE)
                try { Downloads.pauseAll() } catch (_: Throwable) { }
            lockOff()
            stopSelf()
            return START_NOT_STICKY
        }
        lockOn()
        if (intent?.action == A_PAUSE) {
            try { Downloads.pauseAll() } catch (_: Throwable) { }
            // Started only for the pause action (nothing running):
            // do not linger foreground holding wake/wifi locks.
            if (try { Downloads.summary().count == 0 }
                catch (_: Throwable) { true }) {
                lockOff()
                try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (_: Throwable) {}
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        lockOff()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
