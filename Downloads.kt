package com.onair.tv

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.SystemClock
import android.provider.MediaStore
import android.webkit.CookieManager
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.net.URLDecoder
import java.net.UnknownHostException
import java.util.Collections
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.SSLException

/*
 * Onair download engine (Part 1).
 * - Direct links (mp4, mkv, ...): up to 32 parallel parts, pause / resume, retry, speed limit.
 * - HLS (m3u8): downloads every segment, supports AES-128, joins them into one .ts / .mp4 file.
 * - DRM-protected, live and unsupported streams are refused with a clear message.
 * - Finished files are saved to  Download/<subDir>  (MediaStore on Android 10+).
 * No UI in this file. The UI (Part 2 and 3) only calls the functions of [Downloads].
 */

enum class DlState { QUEUED, RUNNING, SAVING, WAITING_WIFI, PAUSED, DONE, FAILED }

/** Everything the "Download file!" dialog collects. */
class DlRequest(
    val url: String,
    val name: String,
    val ext: String,
    val ref: String = "",
    val ua: String = "",
    val cookie: String = "",
    val parts: Int = 8,
    val limitBps: Long = 0L,
    val wifiOnly: Boolean = false,
    val retry: Boolean = true,
    val subDir: String = "Onair",
    val hls: Boolean = false,
    val hlsPick: String = "",
    val incog: Boolean = false      // started in an Undercover tab
)

class DlItem(val id: Long) {
    var url = ""
    var name = ""
    var ext = "mp4"
    var ref = ""
    var cookie = ""
    var ua = ""
    var parts = 8
    @Volatile var limitBps = 0L          // bytes per second, 0 = max
    var wifiOnly = false
    var retry = true
    var subDir = "Onair"
    var hls = false
    var hlsPick = ""
    var incog = false               // an Undercover download: marked in the list, removed from it when Undercover closes
    var created = System.currentTimeMillis()
    @Volatile var finishedAt = 0L
    @Volatile var state = DlState.QUEUED
    @Volatile var total = -1L
    val doneBytes = AtomicLong(0)
    @Volatile var speed = 0L
    @Volatile var error = ""
    @Volatile var outUri = ""
    @Volatile var resumable = false
    @Volatile var partDone = LongArray(0)
    @Volatile var segCount = 0
    @Volatile var lastDone = 0L

    val done: Long get() = doneBytes.get()
    val fileName: String get() = "$name.$ext"

    /** 0..1, or -1 when the total size is not known. */
    fun progress(): Float = if (total > 0) (done.toFloat() / total).coerceIn(0f, 1f) else -1f

    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id); put("url", url); put("name", name); put("ext", ext)
        put("ref", ref)
        // Undercover cookies live in memory only, never in prefs.
        put("cookie", if (incog) "" else cookie)
        put("ua", ua); put("parts", parts)
        put("limit", limitBps); put("wifi", wifiOnly); put("retry", retry)
        put("sub", subDir); put("hls", hls); put("pick", hlsPick); put("inc", incog)
        put("created", created); put("fin", finishedAt); put("state", state.name)
        put("total", total); put("done", done); put("err", error); put("out", outUri)
        put("res", resumable); put("seg", segCount)
        put("pd", JSONArray(partDone.toList()))
    }

    companion object {
        fun fromJson(o: JSONObject): DlItem {
            val i = DlItem(o.getLong("id"))
            i.url = o.optString("url")
            // Re-filter on restore, same as add(): a tampered name/
            // subDir must not traverse out of Download/ in publish().
            i.name = o.optString("name").replace(Regex("[\\/:*?\"<>|\\p{Cntrl}]"), "_").trim().trim('.').take(100).ifBlank { "video" }
            // Re-filter on restore, same as add(): a tampered ext
            // must not traverse out of Download/ in publish().
            i.ext = o.optString("ext", "mp4").filter { it.isLetterOrDigit() }.lowercase().take(10).ifBlank { "mp4" }
            i.url = i.url.take(8192)
            i.ref = o.optString("ref").take(4096)
            i.cookie = o.optString("cookie").take(8192)
            i.ua = o.optString("ua").take(512)
            i.parts = o.optInt("parts", 8).coerceIn(1, 32); i.limitBps = o.optLong("limit", 0L).coerceAtLeast(0L)
            i.wifiOnly = o.optBoolean("wifi"); i.retry = o.optBoolean("retry", true)
            i.subDir = o.optString("sub", "Onair").replace(Regex("[\\/:*?\"<>|\\p{Cntrl}]"), "_").trim().trim('.').take(100).ifBlank { "Onair" }; i.hls = o.optBoolean("hls"); i.hlsPick = o.optString("pick").take(8192); i.incog = o.optBoolean("inc")
            i.created = o.optLong("created"); i.finishedAt = o.optLong("fin")
            i.state = try { DlState.valueOf(o.optString("state")) } catch (_: Throwable) { DlState.PAUSED }
            i.total = o.optLong("total", -1L).coerceAtLeast(-1L); i.doneBytes.set(o.optLong("done").coerceAtLeast(0L))
            i.error = o.optString("err").take(200)
            i.outUri = o.optString("out").take(2048)
            i.resumable = o.optBoolean("res"); i.segCount = o.optInt("seg").coerceAtLeast(0)
            val a = o.optJSONArray("pd")
            // Cap at the 32-part max: a corrupt/huge saved pd array
            // must not allocate unbounded on restore.
            i.partDone = LongArray(minOf(a?.length() ?: 0, 32)) { k -> a!!.optLong(k, 0L).coerceAtLeast(0L) }
            return i
        }
    }
}

/** One quality of an HLS stream. */
class HlsVar(val url: String, val bandwidth: Long, val res: String)

/** Result of looking at a link before downloading (used by the dialog). */
class Probe(
    val ok: Boolean,
    val size: Long = -1L,
    val resume: Boolean = false,
    val name: String = "",
    val ext: String = "",
    val hls: Boolean = false,
    val variants: List<HlsVar> = emptyList(),
    val duration: Double = 0.0,
    val error: String = ""
)

class DlSummary(val count: Int, val percent: Int, val speed: Long, val first: String)

private class DlException(msg: String, val fatal: Boolean = false) : IOException(msg)

private class HlsSeg(val url: String, val key: String?, val iv: String?, val seq: Long)
private class HlsMedia(val segs: List<HlsSeg>, val mapUrl: String?, val duration: Double)
private class HlsTask(val file: File, val url: String, val seg: HlsSeg?)

/** Shared speed limit for all parts of one download. */
private class Limiter(@Volatile var bps: Long) {
    private var start = System.nanoTime()
    private var sent = 0L

    @Synchronized
    fun take(n: Int, job: DlJob) {
        val limit = bps
        if (limit <= 0) return
        val now = System.nanoTime()
        if (now - start > 1_000_000_000L) { start = now; sent = 0 }
        sent += n
        var waitMs = (sent * 1000L / limit) - (now - start) / 1_000_000L
        while (waitMs > 0 && !job.dead) {
            val s = if (waitMs > 100L) 100L else waitMs
            Thread.sleep(s)
            waitMs -= s
        }
    }
}

/** One running attempt of a download. */
private class DlJob(val item: DlItem, val prev: DlJob? = null) {
    @Volatile var stop = false                 // paused or removed by the person
    @Volatile var broken: Throwable? = null    // a part failed for good
    val limiter = Limiter(item.limitBps)
    val finished = CountDownLatch(1)
    private val conns = Collections.synchronizedSet(HashSet<HttpURLConnection>())
    val dead: Boolean get() = stop || broken != null

    fun track(c: HttpURLConnection) {
        conns.add(c)
        if (dead) { try { c.disconnect() } catch (_: Throwable) {} }
    }
    fun untrack(c: HttpURLConnection) { conns.remove(c) }
    private fun killConns() {
        val l = synchronized(conns) { ArrayList(conns) }
        for (c in l) { try { c.disconnect() } catch (_: Throwable) {} }
    }
    fun abort() { stop = true; killConns() }
    fun fail(e: Throwable) { if (broken == null) broken = e; killConns() }
}

object Downloads {

    private const val MAX_ACTIVE = 3
    private const val DEFAULT_UA =
        "Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"

    private lateinit var app: Context
    private var ready = false
    private val items = CopyOnWriteArrayList<DlItem>()
    private val jobs = ConcurrentHashMap<Long, DlJob>()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val pool = Executors.newCachedThreadPool()
    private val idGen = AtomicLong(System.currentTimeMillis())
    private var tickerOn = false
    private var netCallback: ConnectivityManager.NetworkCallback? = null
    private var lastTick = 0L
    private var tickCount = 0

    // ------------------------------------------------------------------ public API

    /** Call once at app start (safe to call again). */
    @Synchronized
    fun setup(ctx: Context) {
        if (ready) return
        app = ctx.applicationContext
        try {
            val s = app.getSharedPreferences("onair_dl", Context.MODE_PRIVATE).getString("items", "[]") ?: "[]"
            val a = JSONArray(s)
            val seenIds = HashSet<Long>()
            for (k in 0 until minOf(a.length(), 500)) {
                val it = try {
                    DlItem.fromJson(a.getJSONObject(k))
                } catch (_: Throwable) { continue }
                // Duplicate ids (corrupt/tampered record) collide in
                // the jobs map and on the same .part temp file: two
                // rows writing one file. Keep the first only.
                if (it.id <= 0L || !seenIds.add(it.id)) continue
                if (it.id >= idGen.get() && it.id < Long.MAX_VALUE - 1)
                    idGen.set(it.id + 1)
                // Undercover downloads of an earlier run are not listed again (the saved files stay on the phone)
                if (it.incog) { try { cleanTemp(it.id) } catch (_: Throwable) {}; continue }
                // the app was closed while this one was working: wait for the person to resume it.
                // WAITING_WIFI never started and its instruction was "start on Wi-Fi", so it
                // survives a restart as waiting (no service/locks held for it, see kick()).
                if (it.state != DlState.DONE && it.state != DlState.FAILED &&
                    it.state != DlState.WAITING_WIFI) it.state = DlState.PAUSED
                items.add(it)
            }
        } catch (_: Throwable) {}
        ready = true
        watchNetwork()
        resumeWaiting()
    }

    /**
     * WAITING_WIFI items hold no foreground service and no wake/wifi
     * locks (kick/tick treat them as idle). They resume from here when
     * an unmetered network appears (network callback), on app resume,
     * or at setup after a process restart. On a metered network this
     * is a no-op and nothing is started.
     */
    fun resumeWaiting() {
        if (!ready) return
        var woke = false
        synchronized(lock) {
            if (items.none { it.state == DlState.WAITING_WIFI }) {
                // No waiting item, but a running queue whose service
                // start was refused in the background (Android 12+)
                // still needs its foreground service now that the
                // app is back: pump() re-kicks it (jobs cap holds).
                if (items.any { it.state == DlState.RUNNING ||
                        it.state == DlState.SAVING || it.state == DlState.QUEUED }) pump()
                return
            }
            if (isMetered()) return
            for (item in items) {
                if (item.state == DlState.WAITING_WIFI) {
                    item.state = DlState.QUEUED; item.error = ""; woke = true
                }
            }
        }
        if (woke) { save(); changed(); pump() }
    }

    private fun watchNetwork() {
        if (netCallback != null) return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { main.post { resumeWaiting() } }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
                    main.post { resumeWaiting() }
            }
        }
        try {
            val cm = app.getSystemService(Context.CONNECTIVITY_SERVICE)
                as? ConnectivityManager ?: return
            cm.registerDefaultNetworkCallback(cb)
            netCallback = cb
        } catch (_: Throwable) { /* app-resume/setup checks still resume waiting items */ }
    }

    /** Newest first. */
    fun list(): List<DlItem> = items.toList()
    fun get(id: Long): DlItem? = items.firstOrNull { it.id == id }
    fun addListener(l: () -> Unit) { listeners.add(l) }
    fun removeListener(l: () -> Unit) { listeners.remove(l) }

    fun add(r: DlRequest, startNow: Boolean = true): DlItem {
        val item = DlItem(idGen.incrementAndGet())
        item.url = r.url.trim().take(8192)
        item.name = safe(r.name.ifBlank { "video" })
        item.ext = r.ext.filter { it.isLetterOrDigit() }.lowercase().take(10).ifBlank { "mp4" }
        item.ref = r.ref.take(4096); item.ua = r.ua.take(512)
        item.cookie = (if (r.incog) r.cookie
            else r.cookie.ifBlank { cookieFor(r.url) }).take(8192)   // Undercover has its own cookies, never the normal ones
        item.parts = r.parts.coerceIn(1, 32)
        item.limitBps = r.limitBps.coerceAtLeast(0L)
        item.wifiOnly = r.wifiOnly; item.retry = r.retry
        item.subDir = safe(r.subDir).ifBlank { "Onair" }
        item.hls = r.hls; item.hlsPick = r.hlsPick.take(8192); item.incog = r.incog
        item.state = if (startNow && ready) DlState.QUEUED else DlState.PAUSED
        items.add(0, item)
        save(); changed()
        // Before setup() the app lateinit crashed kick() on main.
        if (startNow && ready) pump()
        return item
    }

    /** Saves bytes that are already in memory (a file made inside a web page) as a finished download. */
    fun addLocal(name: String, ext: String, data: ByteArray, subDir: String): Boolean = try {
        val item = DlItem(idGen.incrementAndGet())
        item.url = "local"
        item.name = safe(name.ifBlank { "file" }).ifBlank { "file" }
        item.ext = ext.filter { it.isLetterOrDigit() }.lowercase().take(10).ifBlank { "bin" }
        item.subDir = safe(subDir).ifBlank { "Onair" }
        val f = File(tempDir(), "${item.id}.part")
        f.writeBytes(data)
        try { item.outUri = publish(item, listOf(f)) } finally { f.delete() }
        item.total = data.size.toLong(); item.doneBytes.set(item.total)
        item.finishedAt = System.currentTimeMillis(); item.state = DlState.DONE
        items.add(0, item)
        save(); changed()
        notifyFinished(item, true)
        true
    } catch (_: Throwable) { false }

    /** Keeps bytes that came from inside a web page in a temporary file. Returns the path, or null. */
    fun stage(data: ByteArray): String? = try {
        val f = File(tempDir(), "stage_" + idGen.incrementAndGet() + ".bin")
        f.writeBytes(data)
        f.absolutePath
    } catch (_: Throwable) { null }

    fun start(id: Long) = synchronized(lock) {
        val item = get(id) ?: return@synchronized
        if (item.state == DlState.PAUSED || item.state == DlState.FAILED || item.state == DlState.WAITING_WIFI) {
            item.state = DlState.QUEUED; item.error = ""
            save(); changed(); pump()
        }
    }

    fun pause(id: Long) = synchronized(lock) {
        val item = get(id) ?: return@synchronized
        if (item.state == DlState.RUNNING || item.state == DlState.QUEUED || item.state == DlState.WAITING_WIFI) {
            jobs[id]?.abort()
            item.state = DlState.PAUSED; item.speed = 0; item.error = ""
            save(); changed(); pump()
        }
    }

    fun startAll() { for (i in items) if (i.state == DlState.PAUSED || i.state == DlState.FAILED) start(i.id) }
    fun pauseAll() { for (i in items) pause(i.id) }

    /** Removes it from the list. [deleteFile] also deletes the finished video from the phone. */
    fun remove(id: Long, deleteFile: Boolean) = synchronized(lock) {
        val item = get(id) ?: return@synchronized
        // SAVING is publishing the finished file: removing now races the
        // publish and orphans the file with no row. It finishes in
        // moments and can be removed then (Dart hides delete meanwhile).
        if (item.state == DlState.SAVING) return@synchronized
        jobs[id]?.abort()
        items.remove(item)
        val out = item.outUri
        pool.execute {
            cleanTemp(item.id)
            if (deleteFile && out.isNotEmpty()) deleteOut(out)
        }
        save(); changed(); pump()
    }

    /** True while an Undercover tab is open. When it turns false, Undercover downloads leave the list as they finish. */
    @Volatile var incogOpen = false

    /** Undercover is closed: takes its downloads out of the list. Saved files stay on the phone; running ones leave the list when they end. */
    fun dropIncog() {
        for (i in items) {
            if (i.incog && i.state != DlState.RUNNING && i.state != DlState.QUEUED && i.state != DlState.SAVING) remove(i.id, false)
        }
    }

    fun clearFinished() {
        for (i in items) if (i.state == DlState.DONE || i.state == DlState.FAILED) remove(i.id, false)
    }

    fun setLimit(id: Long, bps: Long) {
        val item = get(id) ?: return
        item.limitBps = bps.coerceAtLeast(0L)
        jobs[id]?.limiter?.bps = item.limitBps
        save()
    }

    /** Looks at a link (size, resume support, name, qualities). Runs in the background; [cb] is called on the main thread. */
    fun probe(url: String, ref: String, ua: String, cookie: String? = null, cb: (Probe) -> Unit) {
        pool.execute {
            val p = try { probeNow(url, ref, ua, cookie) } catch (e: Throwable) { Probe(false, error = friendly(e)) }
            main.post { try { cb(p) } catch (_: Throwable) { } }
        }
    }

    /** [total, free] bytes of the phone storage. */
    @Suppress("DEPRECATION")
    fun storage(): LongArray = try {
        val st = StatFs(Environment.getExternalStorageDirectory().path)
        longArrayOf(st.totalBytes, st.availableBytes)
    } catch (_: Throwable) { longArrayOf(0L, 0L) }

    fun summary(): DlSummary {
        var n = 0; var d = 0L; var t = 0L; var sp = 0L; var known = true; var first = ""
        for (i in items) {
            if (i.state == DlState.RUNNING || i.state == DlState.SAVING) {
                n++; d += i.done; sp += i.speed
                if (i.total > 0) t += i.total else known = false
                if (first.isEmpty()) first = i.fileName
            }
        }
        // d*100 overflowed for a huge restored done value.
        val pct = if (n > 0 && known && t > 0) (d.toDouble() * 100 / t).toInt().coerceIn(0, 100) else -1
        return DlSummary(n, pct, sp, first)
    }

    /** Like "266.22MB". */
    fun size(b: Long): String {
        if (b < 0) return "?"
        val u = arrayOf("B", "KB", "MB", "GB", "TB")
        var v = b.toDouble(); var i = 0
        while (v >= 1024 && i < 4) { v /= 1024; i++ }
        return if (i == 0) "$b B" else String.format(Locale.US, "%.2f%s", v, u[i])
    }

    /** True when the finished file is still on the phone (call off the main thread for many files). */
    fun outputExists(item: DlItem): Boolean {
        val o = item.outUri
        if (o.isEmpty()) return false
        return try {
            if (o.startsWith("content://")) {
                app.contentResolver.openFileDescriptor(Uri.parse(o), "r")?.use { true } ?: false
            } else File(o).exists()
        } catch (_: Throwable) { false }
    }

    // ------------------------------------------------------------------ scheduler

    private fun pump() {
        synchronized(lock) {
            for (item in items.reversed()) {                 // oldest first
                if (item.state != DlState.QUEUED) continue
                if (jobs.size >= MAX_ACTIVE) break
                if (item.wifiOnly && isMetered()) {
                    item.state = DlState.WAITING_WIFI; item.error = "Waiting for Wi-Fi"
                    continue
                }
                val prev = jobs[item.id]
                val job = DlJob(item, prev)
                jobs[item.id] = job
                item.state = DlState.RUNNING; item.speed = 0; item.lastDone = item.done
                pool.execute { runJob(job, prev) }
            }
        }
        kick()
    }

    private fun kick() {
        main.post {
            // WAITING_WIFI alone is idle: no foreground service, no
            // wake/wifi locks, no 500 ms ticker for zero progress.
            // resumeWaiting() (network callback / app resume) restarts
            // it when an unmetered network appears. QUEUED still counts
            // as busy so a just-queued item never loses its service in
            // the gap before pump() starts it.
            val busy = items.any {
                it.state == DlState.RUNNING || it.state == DlState.SAVING ||
                    it.state == DlState.QUEUED
            }
            if (busy) {
                DownloadService.start(app)
                if (!tickerOn) {
                    tickerOn = true
                    lastTick = SystemClock.elapsedRealtime()
                    main.postDelayed(tick, 500)
                }
            } else {
                // Also covers pause/remove of the last active item
                // while a WAITING_WIFI item remains: service and its
                // locks stop now, not at some later tick. A ticker
                // already scheduled ends itself on its next run.
                DownloadService.stop(app)
            }
        }
    }

    private val tick = object : Runnable {
        override fun run() {
            val now = SystemClock.elapsedRealtime()
            val dt = (now - lastTick).coerceAtLeast(1L); lastTick = now
            val metered = isMetered()
            var active = false
            var needPump = false
            var stateChanged = false
            for (item in items) {
                when (item.state) {
                    DlState.RUNNING -> {
                        active = true
                        val d = item.done
                        val inst = ((d - item.lastDone).coerceIn(0L, 1L shl 40)
                            * 1000L / dt).coerceAtMost(1L shl 40)
                        item.lastDone = d
                        item.speed = if (item.speed == 0L) inst else (item.speed * 6 + inst * 4) / 10
                        if (item.wifiOnly && metered) {
                            jobs[item.id]?.abort()
                            item.state = DlState.WAITING_WIFI; item.error = "Waiting for Wi-Fi"; item.speed = 0
                            stateChanged = true
                        }
                    }
                    DlState.SAVING -> { active = true; item.speed = 0 }
                    DlState.WAITING_WIFI -> {
                        // Not active: waiting alone must not keep the
                        // service/locks/ticker alive. While other items
                        // keep the ticker running this still notices
                        // Wi-Fi arriving; otherwise the network
                        // callback / app resume wakes it.
                        if (!metered) {
                            item.state = DlState.QUEUED; item.error = ""
                            needPump = true; stateChanged = true
                        }
                    }
                    DlState.QUEUED -> active = true
                    else -> item.speed = 0
                }
            }
            tickCount++
            // Refresh/save/listener churn only while something is
            // actually moving (or just changed state): a waiting-only
            // queue reaches the else branch once, saves once, and the
            // service/locks stop with the ticker.
            if (active) {
                if (tickCount % 4 == 0) save()
                // start(), not refresh(): if the first service start
                // was refused in the background, refresh() no-ops on
                // a null instance forever and the queue runs with no
                // foreground service/notification. start() refreshes
                // when running and retries (backed off) when not.
                DownloadService.start(app)
                fire()
            } else if (stateChanged) {
                fire()
            }
            if (needPump) pump()
            // needPump just started (or re-parked) an item: keep the
            // ticker/service for one more tick instead of stopping the
            // foreground service and immediately restarting it -- a
            // background restart can be refused on Android 12+. If
            // pump() re-parked it as WAITING_WIFI, the next tick is
            // idle and stops everything then.
            if (active || needPump) main.postDelayed(this, 500)
            else { tickerOn = false; save(); DownloadService.stop(app) }
        }
    }

    private fun changed() { main.post { fire() } }
    private fun fire() { for (l in listeners) { try { l() } catch (_: Throwable) {} } }

    private val saveLock = Any()
    private fun save() = synchronized(saveLock) {
        try {
            val a = JSONArray()
            for (i in items) a.put(i.toJson())
            app.getSharedPreferences("onair_dl", Context.MODE_PRIVATE).edit().putString("items", a.toString()).apply()
        } catch (_: Throwable) {}
    }

    /** True when the phone has no internet right now. */
    private fun offline(): Boolean = try {
        val cm = app.getSystemService(Context.CONNECTIVITY_SERVICE)
            as? ConnectivityManager ?: return true
        val n = cm.activeNetwork
        val c = if (n != null) cm.getNetworkCapabilities(n) else null
        c == null || !c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    } catch (_: Throwable) { false }

    private fun isMetered(): Boolean = try {
        val cm = app.getSystemService(Context.CONNECTIVITY_SERVICE)
            as? ConnectivityManager ?: return true
        // No active network is not "unmetered": isActiveNetworkMetered
        // is false offline, so WAITING_WIFI woke up offline and the
        // download burned its retries into FAILED instead of waiting.
        cm.activeNetwork == null || cm.isActiveNetworkMetered
    } catch (_: Throwable) { false }

    // ------------------------------------------------------------------ one download

    private fun runJob(job: DlJob, prev: DlJob?) {
        val item = job.item
        try {
            // A timed-out wait let the old and new jobs write the same
            // .part/partDone at once (pause -> quick resume). Wait
            // until the previous attempt really ends; pausing this
            // job (stop) still breaks out.
            // Wait the whole chain, not just the immediate prev:
            // pause->resume->pause->resume made the newest job wait
            // only on the middle one (which returns at once when
            // stopped) while the first still wrote the same .part.
            var chain = prev
            while (true) {
                val cur = chain ?: break
                while (!cur.finished.await(500, TimeUnit.MILLISECONDS)) {
                    if (job.stop) return
                }
                chain = cur.prev
            }
            if (job.stop) return
            item.error = ""
            val local = item.url.startsWith("local:")
            // Only staged files under tempDir() may be published (and
            // then deleted): a restored local:/any/path is refused.
            val files = if (local) listOf(localFile(item.url)
                ?: throw DlException("File is gone", true))
            else if (item.hls) runHls(job) else runDirect(job)
            if (job.stop) return
            val bad = job.broken
            if (bad != null) throw bad
            item.state = DlState.SAVING; changed()
            item.outUri = publish(item, files)
            item.total = files.sumOf { it.length() }
            if (local) { try { files[0].delete() } catch (_: Throwable) {} }
            item.doneBytes.set(item.total)
            item.speed = 0; item.finishedAt = System.currentTimeMillis()
            item.state = DlState.DONE
            cleanTemp(item.id)
            notifyFinished(item, true)
        } catch (e: Throwable) {
            if (!job.stop) {
                item.state = DlState.FAILED; item.error = friendly(e); item.speed = 0
                notifyFinished(item, false)
            }
        } finally {
            job.finished.countDown()
            jobs.remove(item.id, job)
            if (!items.contains(item)) cleanTemp(item.id)
            if (item.incog && !incogOpen && (item.state == DlState.DONE || item.state == DlState.FAILED)) items.remove(item)
            save(); changed(); pump()
        }
    }

    // ---------------------------------------------------------------- direct links

    private fun runDirect(job: DlJob): List<File> {
        val item = job.item
        val tmp = File(tempDir(), "${item.id}.part")

        // ask the server for the first byte only: gives the size and tells if resume works
        var size = -1L
        var ranged = false
        var tries = 0
        while (true) {
            try {
                val c0 = open(job, item, item.url, "bytes=0-0")
                try {
                    val code = c0.responseCode
                    if (code == 206) {
                        size = c0.getHeaderField("Content-Range")?.substringAfterLast('/')?.trim()?.toLongOrNull() ?: -1L
                        ranged = size > 0
                    } else if (code in 200..299) {
                        size = c0.contentLengthLong
                    } else throw httpErr(code)
                } finally { job.untrack(c0); try { c0.disconnect() } catch (_: Throwable) {} }
                break
            } catch (e: Throwable) {
                // a short network hiccup at the very start: try again before giving up
                if (job.dead) throw e
                tries++
                val fatal = e is DlException && e.fatal
                if (!item.retry || tries > 3 || fatal) throw e
                sleepMs(1200L * tries, job)
            }
        }

        if (item.total > 0 && size > 0 && item.total != size) {   // the file on the server changed: start over
            item.partDone = LongArray(0); item.doneBytes.set(0); tmp.delete()
        }
        item.total = size
        item.resumable = ranged
        if (!ranged || size <= 0) return downloadSingle(job, tmp)

        val n = (size / (1L shl 20)).toInt().coerceIn(1, item.parts.coerceIn(1, 32))
        val chunk = size / n
        val starts = LongArray(n) { it * chunk }
        val lens = LongArray(n) { if (it == n - 1) size - it * chunk else chunk }
        // partDone is only proof if the temp file really holds those
        // bytes: a truncated/replaced .part with stale partDone used
        // to publish a file full of zero holes as DONE.
        if (item.partDone.size != n || !tmp.exists() || tmp.length() != size ||
            item.partDone.any { it < 0 } ||
            (0 until n).any { item.partDone[it] > lens[it] }) {
            item.partDone = LongArray(n)
            if (tmp.exists()) tmp.delete()
        }
        item.doneBytes.set(item.partDone.sum())

        // tmp already holds `size` bytes; only the publish copy is
        // extra. Adding the remaining bytes again rejected downloads
        // that would have fit.
        val need = size + 30L * 1024 * 1024
        if (freeBytes(tempDir()) < need) throw DlException("Not enough storage space", true)
        RandomAccessFile(tmp, "rw").use { it.setLength(size) }

        val todo = (0 until n).filter { item.partDone[it] < lens[it] }
        if (todo.isNotEmpty()) {
            val ex = Executors.newFixedThreadPool(todo.size)
            val latch = CountDownLatch(todo.size)
            try {
                for (i in todo) ex.execute {
                    try { downloadPart(job, tmp, i, starts[i], lens[i]) }
                    catch (e: Throwable) { if (!job.dead) job.fail(e) }
                    finally { latch.countDown() }
                }
                latch.await()
            } finally { ex.shutdownNow() }
        }
        if (job.stop) return emptyList()
        val bad = job.broken
        if (bad != null) throw bad
        for (i in 0 until n) if (item.partDone[i] < lens[i]) throw IOException("Download incomplete")
        return listOf(tmp)
    }

    private fun downloadPart(job: DlJob, tmp: File, i: Int, start: Long, len: Long) {
        val item = job.item
        var attempt = 0
        var off = 0
        var sinceFail = 0L // bytes since last failure (retry-loop guard)
        RandomAccessFile(tmp, "rw").use { raf ->
            val buf = ByteArray(64 * 1024)
            while (item.partDone[i] < len && !job.dead) {
                try {
                    val from = start + item.partDone[i]
                    val c = open(job, item, item.url, "bytes=$from-${start + len - 1}")
                    try {
                        val code = c.responseCode
                        if (code != 206) {
                            throw if (code in 200..299) DlException("Server stopped supporting resume", true) else httpErr(code)
                        }
                        // A 206 for a DIFFERENT range (buggy/proxy
                        // server) wrote wrong bytes at `from` and
                        // published a corrupt file as DONE.
                        val cr = c.getHeaderField("Content-Range") ?: ""
                        val crm = Regex("bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)").find(cr)
                        if (crm != null) {
                            val cs = crm.groupValues[1].toLongOrNull()
                            val ce = crm.groupValues[2].toLongOrNull()
                            if (cs != from || ce == null || ce < from || ce >= start + len)
                                throw IOException("Server sent the wrong part")
                        }
                        c.inputStream.use { ins ->
                            raf.seek(from)
                            while (!job.dead) {
                                val remain = len - item.partDone[i]
                                if (remain <= 0) break
                                val want = if (remain < buf.size) remain.toInt() else buf.size
                                val r = ins.read(buf, 0, want)
                                if (r < 0) break
                                job.limiter.take(r, job)
                                raf.write(buf, 0, r)
                                item.partDone[i] += r.toLong()
                                item.doneBytes.addAndGet(r.toLong())
                                // Resetting on ANY byte let a server
                                // that sends 1 byte then drops loop
                                // forever; require 1 MB of progress.
                                sinceFail += r.toLong()
                                if (sinceFail >= 1L shl 20) {
                                    attempt = 0; off = 0; sinceFail = 0
                                }
                            }
                        }
                    } finally { job.untrack(c); try { c.disconnect() } catch (_: Throwable) {} }
                    if (item.partDone[i] < len && !job.dead) throw IOException("Connection closed early")
                } catch (e: Throwable) {
                    if (job.dead) return@use
                    sinceFail = 0
                    // no internet: wait up to 10 minutes for it to come back (does not use up the retries)
                    if (item.retry && off < 300 && offline()) { off++; sleepMs(2000L, job); continue }
                    attempt++
                    val fatal = e is DlException && e.fatal
                    if (!item.retry || attempt > 6 || fatal) throw e
                    sleepMs(1000L * attempt, job)
                }
            }
        }
    }

    /** Server cannot resume: one connection, restarts from zero if interrupted. */
    private fun downloadSingle(job: DlJob, tmp: File): List<File> {
        val item = job.item
        var attempt = 0
        var off = 0
        while (true) {
            item.doneBytes.set(0); tmp.delete()
            try {
                val c = open(job, item, item.url, null)
                try {
                    val code = c.responseCode
                    if (code !in 200..299) throw httpErr(code)
                    val len = c.contentLengthLong
                    if (len <= 0) item.total = -1L // stale total from an earlier attempt must not fail this one
                    if (len > 0) {
                        item.total = len
                        // len*2 overflowed for a huge declared length
                        // and bypassed the storage check entirely.
                        if (len > (freeBytes(tempDir()) - 30L * 1024 * 1024) / 2) throw DlException("Not enough storage space", true)
                    }
                    c.inputStream.use { ins ->
                        FileOutputStream(tmp).use { out ->
                            stream(job, ins, out) {
                            // Server sending past its declared length
                            // (or forever, length unknown) filled the
                            // phone; cap at declared / free space.
                            val d = item.doneBytes.addAndGet(it.toLong())
                            if (len > 0 && d > len) throw IOException("Server sent too much data")
                            if (len <= 0 && d > freeBytes(tempDir()) - 30L * 1024 * 1024)
                                throw DlException("Not enough storage space", true)
                        }
                        }
                    }
                } finally { job.untrack(c); try { c.disconnect() } catch (_: Throwable) {} }
                if (job.stop) return emptyList()
                if (item.total > 0 && item.doneBytes.get() < item.total) throw IOException("Connection closed early")
                // A 200 with an empty body published a 0-byte file as
                // DONE; that is a failed download, retry/refuse it.
                if (tmp.length() <= 0L) throw IOException("Server sent an empty file")
                item.total = tmp.length()
                return listOf(tmp)
            } catch (e: Throwable) {
                if (job.stop) return emptyList()
                if (item.retry && off < 300 && offline()) { off++; sleepMs(2000L, job); continue }
                attempt++
                val fatal = e is DlException && e.fatal
                if (!item.retry || attempt > 3 || fatal) throw e
                sleepMs(1500L * attempt, job)
            }
        }
    }

    // ---------------------------------------------------------------- HLS (m3u8)

    private fun runHls(job: DlJob): List<File> {
        val item = job.item
        var mediaUrl = item.url
        var txt = fetchTextRetry(job, item, mediaUrl)
        // Nested masters exist; one level left a master playlist to
        // parseMedia, which called it a live stream. A stale saved
        // pick (expired signed URL, no longer a variant) is ignored
        // for the best current variant instead of failing forever.
        for (level in 0..2) {
            if (!txt.contains("#EXT-X-STREAM-INF")) break
            val vars = parseVariants(txt, mediaUrl)
            val pick = vars.firstOrNull { it.url == item.hlsPick }?.url
                ?: vars.maxByOrNull { it.bandwidth }?.url
            if (pick == null) throw DlException("No video found in this stream", true)
            mediaUrl = pick
            txt = fetchTextRetry(job, item, mediaUrl)
        }
        val pl = parseMedia(txt, mediaUrl)
        item.segCount = pl.segs.size
        item.resumable = true

        val dir = File(tempDir(), "${item.id}_seg"); dir.mkdirs()
        // Saved segments are only proof for THIS playlist: a changed
        // playlist/quality reused same-index segments from the old
        // one and joined a corrupt mix as DONE.
        // Key/IV/init/sequence are part of the identity: same segment
        // URLs under a rotated key or new init segment must not reuse
        // the old decrypted/init files. SHA-256, not hashCode: a
        // 32-bit collision joined another playlist's segments as DONE.
        val fpRaw = mediaUrl + "|" + (pl.mapUrl ?: "") + "|" +
            pl.segs.joinToString("|") { it.url + "," + (it.key ?: "") + "," + (it.iv ?: "") + "," + it.seq }
        val fp = try {
            java.security.MessageDigest.getInstance("SHA-256")
                .digest(fpRaw.toByteArray(Charsets.UTF_8))
                .joinToString("") { "%02x".format(it) }
        } catch (_: Throwable) { fpRaw.hashCode().toString() } + "-" + pl.segs.size
        val fpFile = File(dir, "playlist.fp")
        val oldFp = try { if (fpFile.exists()) fpFile.readText() else null } catch (_: Throwable) { "" }
        if (oldFp != null && oldFp != fp) {
            dir.listFiles()?.forEach { if (it.name.endsWith(".seg")) it.delete() }
        }
        try { fpFile.writeText(fp) } catch (_: Throwable) {}
        val tasks = ArrayList<HlsTask>()
        if (pl.mapUrl != null) tasks.add(HlsTask(File(dir, "init.seg"), pl.mapUrl, null))
        for ((k, s) in pl.segs.withIndex()) tasks.add(HlsTask(File(dir, String.format(Locale.US, "%06d.seg", k)), s.url, s))

        val finBytes = AtomicLong(0)
        val finCount = AtomicInteger(0)
        val todo = ArrayList<HlsTask>()
        for (t in tasks) {
            if (t.file.exists() && t.file.length() > 0) { finBytes.addAndGet(t.file.length()); finCount.incrementAndGet() }
            else todo.add(t)
        }
        item.doneBytes.set(finBytes.get())
        if (finCount.get() > 0) item.total = finBytes.get() * tasks.size / finCount.get()
        else item.total = -1L

        val approx = if (finCount.get() > 0) finBytes.get() / finCount.get() else 1_500_000L
        // approx*tasks*2 overflowed on a huge-segment playlist and
        // bypassed the storage check; compare by division instead.
        if (approx > 0 && tasks.isNotEmpty() &&
            (freeBytes(tempDir()) - 30L * 1024 * 1024) / 2 / tasks.size < approx)
            throw DlException("Not enough storage space", true)

        if (todo.isNotEmpty()) {
            val keys = ConcurrentHashMap<String, ByteArray>()
            val ex = Executors.newFixedThreadPool(item.parts.coerceIn(1, 12))
            val latch = CountDownLatch(todo.size)
            try {
                for (t in todo) ex.execute {
                    try {
                        if (!job.dead) {
                            val len = fetchSeg(job, t, keys)
                            if (len >= 0) {
                                finBytes.addAndGet(len)
                                val c = finCount.incrementAndGet()
                                item.total = finBytes.get() * tasks.size / c
                            }
                        }
                    } catch (e: Throwable) { if (!job.dead) job.fail(e) }
                    finally { latch.countDown() }
                }
                latch.await()
            } finally { ex.shutdownNow() }
        }
        if (job.stop) return emptyList()
        val bad = job.broken
        if (bad != null) throw bad
        for (t in tasks) if (!t.file.exists()) throw IOException("Download incomplete")
        item.ext = if (pl.mapUrl != null) "mp4" else "ts"
        return tasks.map { it.file }
    }

    /** Downloads one segment (decrypting it when needed). Returns its size, or -1 if stopped. */
    private fun fetchSeg(job: DlJob, t: HlsTask, keys: ConcurrentHashMap<String, ByteArray>): Long {
        val item = job.item
        var attempt = 0
        var off = 0
        while (!job.dead) {
            val part = File(t.file.path + ".tmp")
            var got = 0L
            var wantLen = -1L
            val seg = t.seg
            try {
                val c = open(job, item, t.url, null)
                try {
                    val code = c.responseCode
                    if (code !in 200..299) throw httpErr(code)
                    if ((c.contentType ?: "").lowercase().contains("text/html"))
                        throw DlException("Access denied or link expired", true)
                    wantLen = c.contentLengthLong
                    val keyUrl = seg?.key
                    if (seg != null && keyUrl != null) {
                        val bo = ByteArrayOutputStream()
                        c.inputStream.use { ins -> stream(job, ins, bo) {
                            got += it; item.doneBytes.addAndGet(it.toLong())
                            // Encrypted segment is held in memory: an
                            // endless/huge body OOM-killed the process.
                            if (got > 256L * 1024 * 1024)
                                throw DlException("Segment too large", true)
                        } }
                        if (job.dead) return -1
                        // Truncated encrypted segment: decrypting it
                        // either failed pointlessly or, at a block
                        // boundary, published a short segment.
                        if (wantLen > 0 && got != wantLen)
                            throw IOException("Connection closed early")
                        val key = keys.getOrPut(keyUrl) { fetchKey(job, item, keyUrl) }
                        part.writeBytes(decrypt(bo.toByteArray(), key, ivFor(seg)))
                    } else {
                        c.inputStream.use { ins ->
                            FileOutputStream(part).use { out ->
                                stream(job, ins, out) {
                                    got += it; item.doneBytes.addAndGet(it.toLong())
                                    if (got > 512L * 1024 * 1024)
                                        throw DlException("Segment too large", true)
                                }
                            }
                        }
                    }
                } finally { job.untrack(c); try { c.disconnect() } catch (_: Throwable) {} }
                if (job.dead) { part.delete(); return -1 }
                // A truncated segment (known length, short body) is a
                // retry, not a finished segment with a hole in it.
                if (seg == null || seg.key == null) {
                    if (wantLen > 0 && got != wantLen)
                        throw IOException("Connection closed early")
                }
                // A 200 with an empty body renamed to a finished
                // segment and joined a file with a hole as DONE.
                if (got <= 0L) throw IOException("Server sent an empty segment")
                // Decrypted-to-empty (one padding block) likewise.
                if (part.length() <= 0L) throw IOException("Server sent an empty segment")
                if (!part.renameTo(t.file)) throw IOException("Cannot save segment")
                val len = t.file.length()
                item.doneBytes.addAndGet(len - got)
                return len
            } catch (e: Throwable) {
                part.delete()
                item.doneBytes.addAndGet(-got)
                if (job.dead) return -1
                if (item.retry && off < 300 && offline()) { off++; sleepMs(2000L, job); continue }
                attempt++
                val fatal = e is DlException && e.fatal
                if (!item.retry || attempt > 5 || fatal) throw e
                sleepMs(800L * attempt, job)
            }
        }
        return -1
    }

    private fun fetchKey(job: DlJob, item: DlItem, url: String): ByteArray {
        val c = open(job, item, url, null)
        try {
            val code = c.responseCode
            if (code !in 200..299) throw httpErr(code)
            val b = c.inputStream.use { ins ->
                val buf = ByteArray(64)
                var n = 0
                while (n < buf.size) {
                    val r = ins.read(buf, n, buf.size - n)
                    if (r < 0) break
                    n += r
                }
                buf.copyOf(n)
            }
            if (b.size != 16) throw DlException("Cannot get the decryption key", true)
            return b
        } finally { job.untrack(c); try { c.disconnect() } catch (_: Throwable) {} }
    }

    private fun decrypt(data: ByteArray, key: ByteArray, iv: ByteArray): ByteArray {
        val ci = Cipher.getInstance("AES/CBC/PKCS5Padding")
        ci.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
        return ci.doFinal(data)
    }

    private fun ivFor(seg: HlsSeg): ByteArray {
        val iv = ByteArray(16)
        val h = seg.iv
        if (h != null) {
            // Untrusted playlist IV: non-hex threw NumberFormat and
            // retried the segment pointlessly; overlong hex took
            // the wrong (first) 32 chars instead of the low 128 bits.
            val hex = h.removePrefix("0x").removePrefix("0X")
            // Filtering out non-hex silently invented a different IV
            // (garbage decrypt); a malformed IV is fatal, honestly.
            if (hex.isEmpty() || hex.any { it !in '0'..'9' && it !in 'a'..'f' && it !in 'A'..'F' })
                throw DlException("Bad HLS IV", true)
            val s = hex.takeLast(32).padStart(32, '0')
            for (i in 0 until 16) iv[i] = s.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        } else {
            var v = seg.seq
            for (i in 15 downTo 8) { iv[i] = (v and 0xffL).toByte(); v = v shr 8 }
        }
        return iv
    }

    private fun attrs(s: String): Map<String, String> {
        val m = HashMap<String, String>()
        Regex("([A-Za-z0-9-]+)=(\"[^\"]*\"|[^,]*)").findAll(s).forEach {
            m[it.groupValues[1].uppercase()] = it.groupValues[2].trim().trim('"')
        }
        return m
    }

    private fun resolve(base: String, rel: String): String =
        try { URL(URL(base), rel).toString() } catch (_: Throwable) { rel }

    private fun parseVariants(txt: String, base: String): List<HlsVar> {
        val out = ArrayList<HlsVar>()
        var pend: Map<String, String>? = null
        for (raw in txt.lineSequence()) {
            val l = raw.trim()
            if (l.startsWith("#EXT-X-STREAM-INF:")) {
                pend = attrs(l.substringAfter(':'))
            } else if (l.isNotEmpty() && !l.startsWith("#") && pend != null) {
                if (out.size >= 200) break
                out.add(HlsVar(resolve(base, l), pend["BANDWIDTH"]?.toLongOrNull() ?: 0L, pend["RESOLUTION"] ?: ""))
                pend = null
            }
        }
        return out
    }

    private fun parseMedia(txt: String, base: String): HlsMedia {
        var seq = 0L
        var key: String? = null
        var iv: String? = null
        var map: String? = null
        var dur = 0.0
        var end = false
        val segs = ArrayList<HlsSeg>()
        for (raw in txt.lineSequence()) {
            val l = raw.trim()
            if (l.isEmpty()) continue
            if (l.startsWith("#")) {
                if (l.startsWith("#EXT-X-MEDIA-SEQUENCE:")) {
                    seq = l.substringAfter(':').trim().toLongOrNull() ?: 0L
                } else if (l.startsWith("#EXT-X-KEY:")) {
                    val a = attrs(l.substringAfter(':'))
                    val m = (a["METHOD"] ?: "NONE").uppercase()
                    if (m == "NONE") { key = null; iv = null }
                    else if (m == "AES-128") {
                        key = a["URI"]?.let { resolve(base, it) }
                            ?: throw DlException("This video is protected (DRM) and cannot be downloaded", true)
                        iv = a["IV"]
                    }
                    else throw DlException("This video is protected (DRM) and cannot be downloaded", true)
                } else if (l.startsWith("#EXT-X-MAP:")) {
                    val a = attrs(l.substringAfter(':'))
                    if (a.containsKey("BYTERANGE"))
                        throw DlException("This stream type is not supported", true)
                    val newMap = a["URI"]?.let { resolve(base, it) }
                        ?: throw DlException("This stream type is not supported", true)
                    // A second, different init segment mid-playlist:
                    // joining every segment behind the LAST map
                    // published a corrupt file. Refuse honestly.
                    if ((map != null && map != newMap) || segs.isNotEmpty() && map == null)
                        throw DlException("This stream type is not supported", true)
                    map = newMap
                } else if (l.startsWith("#EXT-X-BYTERANGE")) {
                    throw DlException("This stream type is not supported", true)
                } else if (l.startsWith("#EXTINF:")) {
                    dur += l.substringAfter(':').substringBefore(',').trim().toDoubleOrNull() ?: 0.0
                } else if (l.startsWith("#EXT-X-ENDLIST")) {
                    end = true
                }
            } else {
                if (segs.size >= 20_000)
                    throw DlException("This stream type is not supported", true)
                segs.add(HlsSeg(resolve(base, l), key, iv, seq + segs.size))
            }
        }
        if (!end) throw DlException("Live streams cannot be downloaded", true)
        if (segs.isEmpty()) throw DlException("No video found in this stream", true)
        return HlsMedia(segs, map, dur)
    }

    /** Same as [fetchText], but tries again on a short network problem (when Retry is on). */
    private fun fetchTextRetry(job: DlJob, item: DlItem, url: String): String {
        var tries = 0
        while (true) {
            try {
                return fetchText(item, url)
            } catch (e: Throwable) {
                if (job.dead) throw e
                tries++
                val fatal = e is DlException && e.fatal
                if (!item.retry || tries > 3 || fatal) throw e
                sleepMs(1200L * tries, job)
            }
        }
    }

    private fun fetchText(item: DlItem, url: String): String {
        val c = open(null, item, url, null)
        try {
            val code = c.responseCode
            if (code !in 200..299) throw httpErr(code)
            return c.inputStream.use { s ->
                val bo = ByteArrayOutputStream()
                val buf = ByteArray(16384)
                var tot = 0
                while (true) {
                    val n = s.read(buf)
                    if (n <= 0) break
                    bo.write(buf, 0, n); tot += n
                    if (tot > 3_000_000)
                        throw DlException("Playlist too large", true)
                }
                bo.toString("UTF-8")
            }
        } finally { try { c.disconnect() } catch (_: Throwable) {} }
    }

    // ---------------------------------------------------------------- probe

    private fun probeNow(url: String, ref: String, ua: String, cookie: String? = null): Probe {
        if (url.startsWith("local:")) {
            val f = localFile(url)
            return if (f != null && f.exists()) Probe(true, f.length(), false) else Probe(false, error = "File is gone")
        }
        val tmp = DlItem(0L).also { it.url = url; it.ref = ref; it.ua = ua; it.cookie = cookie ?: cookieFor(url); it.incog = cookie != null }
        val looksHls = Regex("\\.m3u8(\\?|#|$)", RegexOption.IGNORE_CASE).containsMatchIn(url)
        if (looksHls) return probeHls(tmp, url)

        val c = open(null, tmp, url, "bytes=0-0")
        try {
            val code = c.responseCode
            if (code !in 200..299) throw httpErr(code)
            val ctype = (c.contentType ?: "").lowercase()
            if (ctype.contains("mpegurl")) { c.disconnect(); return probeHls(tmp, url) }
            var size = -1L
            var resume = false
            if (code == 206) {
                size = c.getHeaderField("Content-Range")?.substringAfterLast('/')?.trim()?.toLongOrNull() ?: -1L
                resume = size > 0
            } else {
                size = c.contentLengthLong
            }
            val full = dispName(c.getHeaderField("Content-Disposition")).ifBlank { nameFromUrl(c.url.toString()) }
            val pair = splitName(full, ctype)
            // Landing page served at a .mp4-looking URL: ext html lets
            // the caller refuse it instead of saving a web page.
            val ext = if (ctype.contains("text/html")) "html" else pair.second
            return Probe(true, size, resume, pair.first, ext)
        } finally { try { c.disconnect() } catch (_: Throwable) {} }
    }

    private fun probeHls(tmp: DlItem, url: String): Probe {
        var txt = fetchText(tmp, url)
        if (!txt.contains("#EXTM3U")) throw DlException("This is not a valid video stream")
        // Nested masters: runHls walks up to 3 levels, probe walked
        // one and refused a downloadable stream as live/invalid.
        var vars = parseVariants(txt, url)
        var best = vars.maxByOrNull { it.bandwidth }
        var mediaUrl = url
        for (level in 0..2) {
            val pick = best?.url ?: break
            mediaUrl = pick
            txt = fetchText(tmp, mediaUrl)
            if (!txt.contains("#EXT-X-STREAM-INF")) break
            vars = parseVariants(txt, mediaUrl)
            best = vars.maxByOrNull { it.bandwidth }
        }
        val mediaTxt = txt
        val pl = parseMedia(mediaTxt, mediaUrl)
        val chosen = best
        val size = if (chosen != null && chosen.bandwidth > 0 && pl.duration > 0) (chosen.bandwidth * pl.duration / 8).toLong() else -1L
        val nm = splitName(nameFromUrl(url), "").first
        return Probe(true, size, true, nm, if (pl.mapUrl != null) "mp4" else "ts", true, vars, pl.duration)
    }

    // URLDecoder is form decoding: a literal '+' in a file name
    // became a space. Protect it before decoding.
    private fun pctDecode(v: String): String =
        URLDecoder.decode(v.replace("+", "%2B"), "UTF-8")

    private fun dispName(h: String?): String {
        if (h == null) return ""
        Regex("filename\\*\\s*=\\s*[^']*'[^']*'([^;]+)", RegexOption.IGNORE_CASE).find(h)?.let {
            return try { pctDecode(it.groupValues[1].trim()) } catch (_: Throwable) { it.groupValues[1] }
        }
        Regex("filename\\s*=\\s*\"?([^\";]+)\"?", RegexOption.IGNORE_CASE).find(h)?.let { return it.groupValues[1].trim() }
        return ""
    }

    private fun nameFromUrl(u: String): String {
        val p = try { URL(u).path } catch (_: Throwable) { "" }
        val last = p.substringAfterLast('/')
        return try { pctDecode(last) } catch (_: Throwable) { last }
    }

    private fun splitName(full: String, ctype: String): Pair<String, String> {
        val f = full.trim()
        val dot = f.lastIndexOf('.')
        val hasExt = dot > 0 && f.length - dot - 1 in 1..5 && f.substring(dot + 1).all { it.isLetterOrDigit() }
        val name = if (hasExt) f.substring(0, dot) else f
        val ext = if (hasExt) f.substring(dot + 1).lowercase() else extFromMime(ctype)
        return Pair(name, ext)
    }

    private fun extFromMime(m: String): String = when {
        m.contains("matroska") -> "mkv"
        m.contains("webm") -> "webm"
        m.contains("mp2t") -> "ts"
        m.contains("quicktime") -> "mov"
        m.contains("audio/mpeg") -> "mp3"
        m.contains("audio/mp4") -> "m4a"
        m.contains("audio/aac") -> "aac"
        m.contains("audio/ogg") -> "ogg"
        m.startsWith("video/") -> "mp4"
        m.isBlank() -> "mp4"
        else -> {
            // any other file type (pdf, zip, apk, docx ...): ask Android for the right extension
            val base = m.substringBefore(';').trim()
            val e = try { android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(base) } catch (_: Throwable) { null }
            if (!e.isNullOrBlank()) e.lowercase() else "bin"
        }
    }

    private fun mimeOf(ext: String): String = when (ext.lowercase()) {
        "mp4", "m4v" -> "video/mp4"
        "mkv" -> "video/x-matroska"
        "webm" -> "video/webm"
        "ts" -> "video/mp2t"
        "mov" -> "video/quicktime"
        "mp3" -> "audio/mpeg"
        "m4a" -> "audio/mp4"
        "aac" -> "audio/aac"
        "ogg" -> "audio/ogg"
        else -> {
            val g = try { android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext.lowercase()) } catch (_: Throwable) { null }
            g ?: "application/octet-stream"
        }
    }

    // ---------------------------------------------------------------- saving to Download/

    private fun publish(item: DlItem, files: List<File>): String {
        val fname = safe(item.name).ifBlank { "video" } + "." + safe(item.ext).ifBlank { "bin" }
        val sub = safe(item.subDir).ifBlank { "Onair" }
        if (Build.VERSION.SDK_INT >= 29) {
            val cr = app.contentResolver
            val cv = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, fname)
                put(MediaStore.Downloads.MIME_TYPE, mimeOf(item.ext))
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/" + sub)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)
                ?: throw DlException("Cannot create the file in Downloads", true)
            try {
                val out = cr.openOutputStream(uri) ?: throw DlException("Cannot write to Downloads", true)
                out.use { copyAll(files, it) }
                val ok = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                // Ignored 0 left the file pending/invisible in
                // Downloads while the row said DONE.
                if (cr.update(uri, ok, null, null) <= 0)
                    throw DlException("Cannot finish the file in Downloads", true)
            } catch (e: Throwable) {
                try { cr.delete(uri, null, null) } catch (_: Throwable) {}
                throw e
            }
            return uri.toString()
        }
        // Android 9 and older: needs the storage permission; falls back to the app's own folder
        @Suppress("DEPRECATION")
        val pub = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), sub)
        val fallback = File(app.getExternalFilesDir(null) ?: app.filesDir, "Download/$sub")
        for (base in listOf(pub, fallback)) {
            try {
                base.mkdirs()
                val target = uniqueFile(base, fname)
                FileOutputStream(target).use { copyAll(files, it) }
                return target.absolutePath
            } catch (_: Throwable) {}
        }
        throw DlException("Cannot save the file", true)
    }

    private fun uniqueFile(dir: File, name: String): File {
        var f = File(dir, name)
        if (!f.exists()) return f
        val base = name.substringBeforeLast('.', name)
        val ext = if (name.contains('.')) "." + name.substringAfterLast('.') else ""
        var k = 1
        while (f.exists()) { f = File(dir, "$base ($k)$ext"); k++ }
        return f
    }

    private fun copyAll(files: List<File>, out: OutputStream) {
        val buf = ByteArray(256 * 1024)
        for (f in files) {
            java.io.FileInputStream(f).use { ins ->
                while (true) {
                    val n = ins.read(buf)
                    if (n < 0) break
                    out.write(buf, 0, n)
                }
            }
        }
        out.flush()
    }

    /** The staged file for a local: URL, only under tempDir(). */
    private fun localFile(url: String): File? = try {
        val f = File(url.removePrefix("local:")).canonicalFile
        if (f.path.startsWith(tempDir().canonicalPath + File.separator)) f else null
    } catch (_: Throwable) { null }

    private fun deleteOut(o: String) {
        try {
            // publish() only returns MediaStore URIs; a restored
            // record naming another provider must not delete there.
            if (o.startsWith("content://media/"))
                app.contentResolver.delete(Uri.parse(o), null, null)
            else if (o.startsWith("content://")) Unit
            else {
                // publish() only ever writes under a Download/ folder
                // (public or app fallback); refuse anything else a
                // restored record might name.
                val f = File(o).canonicalFile
                if (f.path.contains(File.separator + "Download" + File.separator)) f.delete()
            }
        } catch (_: Throwable) {}
    }

    // ---------------------------------------------------------------- notifications

    private fun notifyFinished(item: DlItem, ok: Boolean) {
        try {
            DownloadService.channels(app)
            val li = app.packageManager.getLaunchIntentForPackage(app.packageName)
            // Null launch intent threw here and the finished/failed
            // notification silently never appeared (service build()
            // already guards this; this path did not).
            val pi = li?.let { PendingIntent.getActivity(app, 0, it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT) }
            // Lock screen shows only the generic public version: the
            // real file name (often an adult title) stays behind unlock.
            val pub = NotificationCompat.Builder(app, DownloadService.CH_DONE)
                .setSmallIcon(if (ok) android.R.drawable.stat_sys_download_done else android.R.drawable.stat_notify_error)
                .setContentTitle("Onair download")
                .setContentText(if (ok) "Download complete" else "Download failed")
                .build()
            val nb = NotificationCompat.Builder(app, DownloadService.CH_DONE)
                .setSmallIcon(if (ok) android.R.drawable.stat_sys_download_done else android.R.drawable.stat_notify_error)
                .setContentTitle(if (ok) "Download complete" else "Download failed")
                .setContentText(if (ok) item.fileName else item.fileName + " · " + item.error)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setPublicVersion(pub)
                .setAutoCancel(true)
            if (pi != null) nb.setContentIntent(pi)
            val n: Notification = nb.build()
            (app.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager)
                ?.notify(10000 + (item.id % 100000).toInt(), n)
        } catch (_: Throwable) {}
    }

    // ---------------------------------------------------------------- helpers

    private fun cookieFor(url: String): String =
        try { CookieManager.getInstance().getCookie(url) ?: "" } catch (_: Throwable) { "" }

    private fun hostOf(u: String): String =
        try { URL(u).host.lowercase() } catch (_: Throwable) { "" }

    private fun cleanHeader(v: String): String =
        v.replace(Regex("[\\r\\n\\u0000-\\u001f\\u007f]"), " ").trim().take(8192)

    /** Origin-only referer (scheme://host/), or "" if not a web URL. */
    private fun originOf(u: String): String = try {
        val url = URL(u)
        if (url.protocol != "http" && url.protocol != "https") ""
        else url.protocol + "://" + url.host +
            (if (url.port > 0) ":" + url.port else "") + "/"
    } catch (_: Throwable) { "" }

    /**
     * Opens a connection and follows redirects by hand, so headers
     * stay scoped: the cookie only goes to its own site, the page
     * referer only to the first hop (a cross-host redirect gets the
     * previous origin, never the exact page path), and neither
     * survives an https -> http downgrade in cleartext. A plain
     * http site downloading over http keeps its own cookie/referer
     * (that is how the site itself works).
     */
    private fun open(job: DlJob?, item: DlItem, url: String, range: String?): HttpURLConnection {
        var u = url
        var referer = cleanHeader(item.ref).takeIf {
            (it.startsWith("http://", true) || it.startsWith("https://", true)) &&
                hostOf(it).isNotEmpty() && it.none { ch -> ch.isWhitespace() }
        } ?: ""
        if (referer.startsWith("https://", true) &&
            u.startsWith("http://", true)) referer = originOf(referer)
        val secureStart = item.url.startsWith("https://", true) ||
            item.ref.startsWith("https://", true)
        for (hop in 0..7) {
            if (!u.startsWith("http://", true) && !u.startsWith("https://", true))
                throw DlException("Bad link", true)
            val c = URL(u).openConnection() as HttpURLConnection
            c.instanceFollowRedirects = false
            c.connectTimeout = 15000
            c.readTimeout = 25000
            c.setRequestProperty("User-Agent",
                cleanHeader(item.ua).ifBlank { DEFAULT_UA })
            c.setRequestProperty("Accept", "*/*")
            c.setRequestProperty("Accept-Encoding", "identity")
            if (referer.isNotEmpty()) c.setRequestProperty("Referer", referer)
            val downgraded = secureStart && u.startsWith("http://", true)
            val ck = if (downgraded) ""
                else if (hostOf(u) == hostOf(item.url)) item.cookie
                else if (item.incog) "" else cookieFor(u)
            val cleanCk = cleanHeader(ck)
            if (cleanCk.isNotEmpty()) c.setRequestProperty("Cookie", cleanCk)
            if (range != null) c.setRequestProperty("Range", range)
            job?.track(c)
            val code = c.responseCode
            if (code in 301..303 || code == 307 || code == 308) {
                val loc = c.getHeaderField("Location")
                job?.untrack(c)
                try { c.disconnect() } catch (_: Throwable) {}
                if (loc.isNullOrEmpty()) throw DlException("Bad redirect from the server")
                val next = URL(URL(u), loc).toString()
                referer = when {
                    // https -> http: no referer in cleartext at all.
                    u.startsWith("https://", true) &&
                        next.startsWith("http://", true) -> ""
                    // Cross-host: previous origin only, no page path.
                    hostOf(next) != hostOf(u) -> originOf(u)
                    else -> referer
                }
                u = next
                continue
            }
            return c
        }
        throw DlException("Too many redirects")
    }

    private fun stream(job: DlJob, ins: InputStream, out: OutputStream, count: (Int) -> Unit) {
        val buf = ByteArray(64 * 1024)
        while (!job.dead) {
            val n = ins.read(buf)
            if (n < 0) break
            job.limiter.take(n, job)
            out.write(buf, 0, n)
            count(n)
        }
    }

    private fun sleepMs(ms: Long, job: DlJob) {
        var left = ms
        while (left > 0 && !job.dead) {
            val s = if (left > 100L) 100L else left
            Thread.sleep(s); left -= s
        }
    }

    private fun tempDir(): File = File(app.getExternalFilesDir(null) ?: app.filesDir, "dl").apply { mkdirs() }

    private fun cleanTemp(id: Long) {
        try {
            File(tempDir(), "$id.part").delete()
            File(tempDir(), "${id}_seg").deleteRecursively()
        } catch (_: Throwable) {}
    }

    private fun freeBytes(f: File): Long = try { StatFs(f.path).availableBytes } catch (_: Throwable) { Long.MAX_VALUE }

    private fun safe(s: String): String =
        s.replace(Regex("[\\/:*?\"<>|\\p{Cntrl}]"), "_").trim().trim('.').take(100)

    private fun httpErr(code: Int) = DlException(
        when (code) {
            401, 403 -> "Access denied or link expired (HTTP $code)"
            404 -> "File not found (HTTP 404)"
            410 -> "Link expired (HTTP 410)"
            429 -> "Too many requests (HTTP 429)"
            else -> "Server error (HTTP $code)"
        },
        code in 400..499 && code != 408 && code != 429
    )

    private fun friendly(e: Throwable): String = when {
        e is DlException -> e.message ?: "Download failed"
        e is UnknownHostException || e is ConnectException || e is SocketTimeoutException || e is SSLException ->
            "Network error. Check your connection"
        (e.message ?: "").contains("space", true) -> "Not enough storage space"
        else -> (e.message ?: "Download failed").take(90)
    }
}
