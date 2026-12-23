package com.onair.tv

import android.app.ActivityManager
import android.content.Context
import android.os.PowerManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffColorFilter
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.os.Build
import android.provider.Settings
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.Collections
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.random.Random

/**
 * Real internet speed test (ping, download, upload) against Cloudflare's public test server,
 * shown as a black hole: the disk spins, particles fall in (download) or fly out (upload),
 * and a pulse travels out and back for every ping sample. Every number on screen is measured.
 */

// ---------------------------------------------------------------------------------------------
//  Measuring
// ---------------------------------------------------------------------------------------------

private class SpeedEngine(private val l: SpeedEngine.Listener) {

    interface Listener {
        fun onStage(stage: Int)                              // 1 ping, 2 download, 3 upload
        fun onPing(ms: Double)                               // one finished ping sample
        fun onPingDone(ms: Double, jitter: Double)
        fun onLive(stage: Int, mbps: Double, progress: Float)
        fun onStageDone(stage: Int, mbps: Double)            // NaN = this stage was not available
        fun onFinished(bytes: Long)
        fun onError(code: Int)                               // 1 server not reachable, 2 download failed
    }

    private companion object {
        const val DOWN = "https://speed.cloudflare.com/__down?bytes="
        const val UP = "https://speed.cloudflare.com/__up"
    }

    @Volatile private var cancelled = false
    private var worker: Thread? = null
    private val conns: MutableSet<HttpURLConnection> =
        Collections.newSetFromMap(ConcurrentHashMap<HttpURLConnection, Boolean>())
    private val total = AtomicLong(0)
    private var dataBytes = 0L

    val running: Boolean get() = worker?.isAlive == true

    fun start() {
        if (running) return
        cancelled = false
        val t = Thread {
            try {
                runAll()
            } catch (e: Throwable) {
                if (!cancelled) l.onError(1)
            }
        }
        t.isDaemon = true
        worker = t
        t.start()
    }

    fun cancel() {
        cancelled = true
        worker?.interrupt()
        closeAll()
    }

    private fun closeAll() {
        for (c in conns.toList()) try { c.disconnect() } catch (_: Throwable) {}
        conns.clear()
    }

    private fun connect(url: String, post: Boolean = false): HttpURLConnection {
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 8000
        c.readTimeout = 8000
        c.useCaches = false
        // without this Android may ask for gzip and count the unpacked size
        c.setRequestProperty("Accept-Encoding", "identity")
        c.setRequestProperty("Cache-Control", "no-store")
        c.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android) Onair")
        if (post) {
            c.requestMethod = "POST"
            c.doOutput = true
        }
        conns.add(c)
        return c
    }

    private fun runAll() {
        dataBytes = 0
        l.onStage(1)
        val samples = ArrayList<Double>()
        var fails = 0
        for (i in 0 until 12) {
            if (cancelled) return
            val t0 = System.nanoTime()
            try {
                val c = connect(DOWN + "0&r=" + System.nanoTime())
                val code = c.responseCode
                if (code !in 200..299) throw IOException("HTTP $code")
                c.inputStream.use { ins ->
                    val b = ByteArray(512)
                    while (ins.read(b) >= 0) { /* nothing to read, just finish the request */ }
                }
                conns.remove(c)
                val ms = (System.nanoTime() - t0) / 1e6
                dataBytes += 1500
                if (i > 0) samples.add(ms)           // the first request also pays for DNS and TLS
                l.onPing(ms)
            } catch (e: Throwable) {
                if (cancelled) return
                fails++
                if (fails >= 4) { l.onError(1); return }
            }
            try { Thread.sleep(110) } catch (_: InterruptedException) { return }
        }
        if (samples.isEmpty()) { l.onError(1); return }
        val sorted = samples.sorted()
        val median = sorted[sorted.size / 2]
        var jit = 0.0
        for (i in 1 until samples.size) jit += abs(samples[i] - samples[i - 1])
        jit /= max(1, samples.size - 1)
        l.onPingDone(median, jit)

        if (cancelled) return
        l.onStage(2)
        val d = transfer(false, 4, 8000L)
        if (cancelled) return
        if (d.isNaN()) { l.onError(2); return }
        l.onStageDone(2, d)

        try { Thread.sleep(500) } catch (_: InterruptedException) { return }
        if (cancelled) return
        l.onStage(3)
        val u = transfer(true, 3, 6000L)
        if (cancelled) return
        l.onStageDone(3, u)
        l.onFinished(dataBytes)
    }

    /** Runs [streams] parallel connections for [durMs] and returns Mbps (NaN when nothing could be transferred). */
    private fun transfer(up: Boolean, streams: Int, durMs: Long): Double {
        val stage = if (up) 3 else 2
        total.set(0)
        val errors = AtomicInteger(0)
        val start = System.nanoTime()
        val deadline = start + durMs * 1_000_000L
        val pool = Executors.newFixedThreadPool(streams)
        repeat(streams) { pool.execute { stream(up, deadline, errors) } }

        val win = java.util.ArrayDeque<LongArray>()
        var warmBytes = -1L
        var warmT = 0L
        try {
            while (true) {
                Thread.sleep(80)
                if (cancelled) break
                val now = System.nanoTime()
                val b = total.get()
                win.addLast(longArrayOf(now, b))
                while (win.size > 1 && now - win.peekFirst()!![0] > 1_000_000_000L) win.pollFirst()
                val first = win.peekFirst()!!
                val dt = (now - first[0]) / 1e9
                val mbps = if (dt > 0.05) (b - first[1]) * 8.0 / dt / 1e6 else 0.0
                if (warmBytes < 0 && now - start >= 1_500_000_000L) { warmBytes = b; warmT = now }   // skip TCP ramp-up
                l.onLive(stage, mbps, ((now - start) / (durMs * 1e6)).toFloat().coerceIn(0f, 1f))
                if (now >= deadline) break
                if (b == 0L && errors.get() >= streams * 3) break
            }
        } catch (_: InterruptedException) {
        }
        val end = System.nanoTime()
        val bytes = total.get()
        pool.shutdownNow()
        closeAll()
        dataBytes += bytes
        if (cancelled || bytes <= 0L) return Double.NaN
        return if (warmBytes >= 0 && end - warmT > 500_000_000L)
            (bytes - warmBytes) * 8.0 / ((end - warmT) / 1e9) / 1e6
        else bytes * 8.0 / ((end - start) / 1e9) / 1e6
    }

    private fun stream(up: Boolean, deadline: Long, errors: AtomicInteger) {
        val buf = ByteArray(65536)
        if (up) Random.nextBytes(buf)        // random data does not shrink on the way
        while (!cancelled && System.nanoTime() < deadline) {
            var c: HttpURLConnection? = null
            try {
                if (!up) {
                    c = connect(DOWN + "25000000&r=" + System.nanoTime())
                    if (c.responseCode !in 200..299) throw IOException("HTTP")
                    c.inputStream.use { ins ->
                        while (!cancelled && System.nanoTime() < deadline) {
                            val n = ins.read(buf)
                            if (n < 0) break
                            total.addAndGet(n.toLong())
                        }
                    }
                } else {
                    c = connect(UP, post = true)
                    val size = 4 * 1024 * 1024
                    c.setFixedLengthStreamingMode(size)
                    c.setRequestProperty("Content-Type", "application/octet-stream")
                    c.outputStream.use { os ->
                        var sent = 0
                        while (sent < size && !cancelled && System.nanoTime() < deadline) {
                            val n = min(buf.size, size - sent)
                            os.write(buf, 0, n)
                            sent += n
                            total.addAndGet(n.toLong())
                        }
                        if (sent < size) throw IOException("stopped")   // time is up: do not finish this body
                    }
                    c.responseCode
                }
            } catch (e: Throwable) {
                errors.incrementAndGet()
                if (!cancelled) try { Thread.sleep(200) } catch (_: InterruptedException) { return }
            } finally {
                if (c != null) {
                    conns.remove(c)
                    try { c.disconnect() } catch (_: Throwable) {}
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
//  The screen
// ---------------------------------------------------------------------------------------------

class SpeedTestView(
    ctx: Context,
    private val trRaw: (String) -> String,
    private val onClose: () -> Unit,
    accent: Int = 0xFFF3F1EA.toInt()
) : View(ctx) {

    // the theme colour of the app, a little brighter so it glows on black (default = the old warm white)
    private val WARM: Int = if (accent == 0xFFF3F1EA.toInt()) accent else Color.rgb(
        (Color.red(accent) * 0.8f + 255 * 0.2f).toInt(),
        (Color.green(accent) * 0.8f + 255 * 0.2f).toInt(),
        (Color.blue(accent) * 0.8f + 255 * 0.2f).toInt()
    )

    private companion object {
        const val IDLE = 0
        const val PING = 1
        const val DOWN = 2
        const val UP = 3
        const val DONE = 4
        const val ERROR = 5

        const val MAXP = 170          // flow particles
        const val STARS = 240
        const val LOGO_SPLIT = 0.5875f   // in the logo pictures: above this line the ring, below it the word
        const val WORD_LIFT = 0.16f      // the word is drawn this much (of the logo height) closer to the ring

        // texts used when the app does not supply a translation
        val FALLBACK = mapOf(
            "st_start" to "Start",
            "st_stop" to "Stop",
            "st_err1" to "Could not reach the test server. Check your internet connection and try again.",
            "st_err2" to "The download test failed. Please try again.",
            "st_r4" to "Excellent connection",
            "st_r3" to "Good connection",
            "st_r2" to "Fair connection",
            "st_r1" to "Slow connection",
            "st_v4k" to "Good for 4K video",
            "st_vhd" to "Good for Full HD video",
            "st_v720" to "Good for HD (720p) video",
            "st_vsd" to "Good for standard quality video",
            "st_vlow" to "Only low quality video will play well"
        )
    }

    private fun tr(k: String): String {
        val v = trRaw(k)
        return if (v == k) (FALLBACK[k] ?: k) else v
    }

    private val d = ctx.resources.displayMetrics.density
    private fun dp(v: Float) = v * d

    // ----- state
    private var state = IDLE
    private var errCode = 0
    private var liveVal = 0.0         // target of the big number
    private var shown = 0.0           // what is drawn (eases towards liveVal)
    private var pingMs = Double.NaN
    private var jitterMs = Double.NaN
    private var downMbps = Double.NaN
    private var upMbps = Double.NaN
    private var upMissing = false
    private var usedBytes = 0L
    private var stageProgress = 0f
    private var flow = 0f             // 0..1 from the measured speed
    private var flowSm = 0f
    private var panelT = 0f           // result panel 0..1
    private var panelStart = -1f
    private var t = 0f                // seconds since the view appeared
    private var lastNs = 0L
    private var attached = false
    private var autoT = 0f            // timer for the repeating stage pulses
    private var coreK = 0f            // core brightness boost (upload)
    private var expandK = 0f          // outer ring breathing (upload)

    // ----- speed / quality
    private var quality = startQuality(ctx)
    private var slow = 0
    private var shake = 0f            // ping: how much the disk trembles (0..1)

    /** Light mode from the start on weak phones: battery saver on, or low RAM. */
    private fun startQuality(c: Context): Float {
        var q = 1f
        try {
            val am = c.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            if (am != null && am.isLowRamDevice) q = 0.35f
            val pm = c.getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null && pm.isPowerSaveMode) q = min(q, 0.35f)
        } catch (_: Throwable) {}
        return q
    }
    private val reduced: Boolean = try {
        Settings.Global.getFloat(ctx.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    } catch (_: Throwable) { false }

    // ----- particles
    private val rnd = Random(7)
    private val pA = FloatArray(MAXP) { rnd.nextFloat() * 6.2832f }
    private val pR = FloatArray(MAXP) { 1.4f + rnd.nextFloat() * 6f }     // in units of the hole radius
    private val pS = FloatArray(MAXP) { 0.6f + rnd.nextFloat() * 0.8f }
    private val sx = FloatArray(STARS) { rnd.nextFloat() }
    private val sy = FloatArray(STARS) { rnd.nextFloat() }
    private val sp = FloatArray(STARS) { rnd.nextFloat() * 6.28f }
    private val sd = FloatArray(STARS) { rnd.nextFloat() }                       // depth: 0 far and tiny, 1 near and bright
    private val sw = FloatArray(STARS) { 0.4f + rnd.nextFloat() * 1.3f }         // twinkle speed

    // pulses: 0 = out and back (ping), 1 = burst that only grows (new stage)
    private val puT = FloatArray(8) { -1f }
    private val puK = IntArray(8)
    private var puNext = 0

    // touch ripple
    private var rpX = 0f
    private var rpY = 0f
    private var rpT = -10f

    // ----- Onair / Orbit logo on the home page (pictures live in the assets folder)
    private val logoA: Bitmap? = loadLogo("logo_onair.png")
    private val logoB: Bitmap? = loadLogo("logo_orbit.png")
    private var logoT = 0f
    private var logoK = 0f            // 0..1 fades in on the home page, out while testing
    private val logoSrc = Rect()
    private val logoDst = RectF()
    private val logoBandR = RectF()
    private val pLogo = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
        colorFilter = PorterDuffColorFilter(WARM, PorterDuff.Mode.SRC_IN)
    }
    private val pMask = Paint(Paint.ANTI_ALIAS_FLAG).apply { xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_IN) }
    private val logoGlow = RadialGradient(0f, 0f, 1f,
        intArrayOf(withA(WARM, 0.22f), withA(WARM, 0.06f), 0x00FFFFFF),
        floatArrayOf(0f, 0.45f, 1f), Shader.TileMode.CLAMP)

    private fun loadLogo(name: String): Bitmap? = try {
        val o = BitmapFactory.Options().apply { inSampleSize = 2 }
        val raw = context.assets.open(name).use { it.readBytes() }
        // Logo assets are seated as base64 text (binary push unavailable);
        // decode either a real PNG or its base64 form.
        val bytes = if (raw.size > 4 && raw[0] == 0x89.toByte()) raw
            else android.util.Base64.decode(String(raw).trim(), android.util.Base64.DEFAULT)
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, o)
    } catch (_: Throwable) { null }

    // ----- paints
    private val pFill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val pLine = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val pTxt = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER }
    private val oval = RectF()
    private val rect = RectF()
    private val tfLight = Typeface.create("sans-serif-light", Typeface.NORMAL)
    private val tfMed = Typeface.create("sans-serif-medium", Typeface.NORMAL)
    private val tfReg = Typeface.create("sans-serif", Typeface.NORMAL)

    private var haloShader: Shader? = null
    private var haloR = 0f
    private var vignette: Shader? = null

    // ----- layout of buttons (set while drawing, used by touch)
    private val closeR = RectF()
    private val mainBtn = RectF()
    private var pressed = 0          // 1 close, 2 main button, 3 hole
    private var pressT = 0f

    private val engine = SpeedEngine(object : SpeedEngine.Listener {
        override fun onStage(stage: Int) { post { enterStage(stage) } }
        override fun onPing(ms: Double) { post { if (state == PING) { liveVal = ms; pulse(0) } } }
        override fun onPingDone(ms: Double, jitter: Double) { post { pingMs = ms; jitterMs = jitter; liveVal = ms } }
        override fun onLive(stage: Int, mbps: Double, progress: Float) {
            post { if (state == stage) { liveVal = mbps; stageProgress = progress } }
        }
        override fun onStageDone(stage: Int, mbps: Double) {
            post {
                if (stage == 2) downMbps = mbps else { upMbps = mbps; upMissing = mbps.isNaN() }
                if (!mbps.isNaN()) liveVal = mbps
            }
        }
        override fun onFinished(bytes: Long) {
            post {
                usedBytes = bytes
                state = DONE
                panelStart = t
                liveVal = downMbps
                pulse(1)
                buzz()
            }
        }
        override fun onError(code: Int) { post { errCode = code; state = ERROR; flow = 0f } }
    })

    init {
        isClickable = true
        setBackgroundColor(0xFF030304.toInt())
        contentDescription = tr("speed")
    }

    // ----------------------------------------------------------------- control

    fun halt() {                // app went to the background: stop measuring (battery, data)
        if (engine.running) {
            engine.cancel()
            if (state == PING || state == DOWN || state == UP) state = IDLE
            flow = 0f
        }
    }

    fun release() {
        engine.cancel()
        attached = false
    }

    private fun startTest() {
        if (engine.running) return
        pingMs = Double.NaN; jitterMs = Double.NaN; downMbps = Double.NaN; upMbps = Double.NaN
        upMissing = false; usedBytes = 0L
        panelStart = -1f; panelT = 0f
        liveVal = 0.0; shown = 0.0; stageProgress = 0f
        state = PING
        pulse(1)
        engine.start()
    }

    private fun stopTest() {
        engine.cancel()
        state = IDLE
        flow = 0f
        liveVal = 0.0
    }

    private fun enterStage(stage: Int) {
        state = stage
        stageProgress = 0f
        liveVal = 0.0
        if (stage != 1) shown = 0.0
        pulse(1)
    }

    private fun pulse(kind: Int) {
        puT[puNext] = t
        puK[puNext] = kind
        puNext = (puNext + 1) % puT.size
        if (kind == 0) autoT = 1.25f
    }

    private fun buzz() {
        try { performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY) } catch (_: Throwable) {}
    }

    // ----------------------------------------------------------------- lifecycle / frames

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        attached = true
        quality = min(quality, startQuality(context))
        lastNs = 0L
        postInvalidateOnAnimation()
    }

    override fun onDetachedFromWindow() {
        attached = false
        engine.cancel()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        vignette = RadialGradient(
            w / 2f, h * 0.36f, max(w, h) * 0.75f,
            intArrayOf(0x00000000, 0x00000000, 0xCC000000.toInt()),
            floatArrayOf(0f, 0.45f, 1f), Shader.TileMode.CLAMP
        )
        haloShader = null
    }

    private fun up(s: String): String {
        val sb = StringBuilder()
        for (ch in s) sb.append(Character.toUpperCase(ch))
        return sb.toString()
    }

    private fun withA(c: Int, a: Float): Int = Color.argb((a.coerceIn(0f, 1f) * 255f).toInt(), Color.red(c), Color.green(c), Color.blue(c))
    private fun lerp(a: Float, b: Float, k: Float) = a + (b - a) * k
    private fun ease(x: Float): Float { val k = x.coerceIn(0f, 1f); return 1f - (1f - k) * (1f - k) * (1f - k) }
    private fun smooth(a: Float, b: Float, x: Float): Float { val k = ((x - a) / (b - a)).coerceIn(0f, 1f); return k * k * (3f - 2f * k) }

    // ----------------------------------------------------------------- update

    private fun update(dt: Float) {
        t += dt
        // adapt to slow phones: fewer particles, no extra glow
        if (dt > 1f / 38f) slow++ else if (slow > 0) slow--
        if (slow > 45 && quality > 0.5f) quality = 0.5f
        if (slow > 120 && quality > 0.3f) quality = 0.3f

        // the big number eases towards the measured one
        val k = 1f - exp(-dt * 9f)
        shown += (liveVal - shown) * k
        val target = when (state) {
            DOWN, UP -> (ln(1.0 + max(0.0, liveVal)) / ln(501.0)).toFloat().coerceIn(0f, 1f)
            PING -> 0.12f
            else -> 0f
        }
        flowSm += (target - flowSm) * (1f - exp(-dt * 3f))
        flow = flowSm

        val running = state == PING || state == DOWN || state == UP
        if (running && !reduced) {
            autoT -= dt
            if (autoT <= 0f) {
                val kind = when (state) { PING -> 0; DOWN -> 2; else -> 1 }
                pulse(kind)
                autoT = if (kind == 0) 1.25f else 0.95f - 0.45f * flow
            }
        }
        val coreTarget = when (state) { UP -> 1f; PING -> 0.35f; DOWN -> 0.2f; else -> 0f }
        coreK += (coreTarget - coreK) * (1f - exp(-dt * 4f))
        expandK += ((if (state == UP) 1f else 0f) - expandK) * (1f - exp(-dt * 2.5f))

        shake += ((if (state == PING) 1f else 0f) - shake) * (1f - exp(-dt * 6f))
        if (!reduced) logoT += dt
        logoK += ((if (state == IDLE) 1f else 0f) - logoK) * (1f - exp(-dt * 6f))
        advanceRings(dt)

        if (state == DONE && panelStart >= 0f) panelT = ((t - panelStart) / 0.9f).coerceIn(0f, 1f)
        if (state != DONE) panelT = max(0f, panelT - dt * 2f)

        if (pressed != 0) pressT = min(1f, pressT + dt * 12f) else pressT = max(0f, pressT - dt * 8f)
    }

    // ----------------------------------------------------------------- drawing

    override fun onDraw(c: Canvas) {
        val now = System.nanoTime()
        val dt = if (lastNs == 0L) 0.016f else ((now - lastNs) / 1e9f).coerceIn(0.001f, 0.05f)
        lastNs = now
        update(dt)

        val w = width.toFloat()
        val h = height.toFloat()
        val ep = ease(panelT)
        val top = dp(10f)
        val baseR = min(w * 0.2f, h * 0.115f)
        val R = baseR * lerp(1f, 0.8f, ep)
        val cx = w / 2f
        val cy = lerp(top + (h - top) * 0.36f, top + (h - top) * 0.30f, ep)

        // background
        c.drawColor(0xFF030304.toInt())
        drawStars(c, w, h)

        val reducedFx = reduced
        // ping: the disk trembles a little
        val shA = if (reducedFx) 0f else shake * R * 0.02f
        val shx = shA * (sin(t * 53f) + 0.6f * sin(t * 31f + 1f))
        val shy = shA * 0.6f * (sin(t * 47f + 2f) + 0.6f * sin(t * 29f))
        val glow = 0.5f + 0.5f * flow + 0.25f * coreK + (if (state == DONE) -0.15f * ep else 0f)

        // halo
        run {
            if (haloShader == null || abs(haloR - R) > 1f) {
                haloR = R
                haloShader = RadialGradient(
                    cx, cy, R * 3.8f,
                    intArrayOf(0x00FFFFFF, withA(WARM, 0.17f), withA(WARM, 0.05f), 0x00FFFFFF),
                    floatArrayOf(0f, 0.26f, 0.5f, 1f), Shader.TileMode.CLAMP
                )
            }
            pFill.shader = haloShader
            pFill.alpha = (255 * glow.coerceIn(0f, 1f)).toInt()
            c.drawCircle(cx, cy, R * 3.8f, pFill)
            pFill.shader = null
            pFill.alpha = 255
        }

        // flow particles (behind the hole)
        drawFlow(c, w, h, cx, cy, R, dt, reducedFx)

        // the whole object sways slowly; the two rings spin inside it (speed follows the measured speed)
        val sway = if (reducedFx) 0f else 10f * sin(t * 0.25f) + 4f * sin(t * 0.11f + 1.3f)
        val ratio = 0.31f + (if (reducedFx) 0f else 0.03f * sin(t * 0.35f))      // how open the flat ring is seen (slowly nods)
        val dsc = 1f + 0.05f * expandK * (0.5f + 0.5f * sin(t * 1.6f))           // upload: rings breathe

        // haze + the half of the flat ring that is behind the sphere
        c.save()
        c.rotate(-4f + sway, cx, cy)
        c.translate(shx, shy)
        drawHaze(c, cx, cy, R, glow, ratio, dsc)
        drawRingB(c, cx, cy, R, glow, ratio, dsc, true)
        c.restore()

        // event horizon: a perfectly black sphere with a soft bright rim
        pFill.shader = null
        pFill.color = 0xFF000000.toInt()
        c.drawCircle(cx, cy, R, pFill)
        pFill.shader = rimShader
        pFill.alpha = (255 * (0.6f + 0.4f * glow).coerceIn(0f, 1f)).toInt()
        c.save()
        c.translate(cx, cy)
        c.scale(R, R)
        c.drawCircle(0f, 0f, 1f, pFill)
        c.restore()
        pFill.shader = null
        pFill.alpha = 255

        // halo ring that wraps the sphere, then the front half of the flat ring
        c.save()
        c.rotate(-4f + sway, cx, cy)
        c.translate(shx, shy)
        drawRingA(c, cx, cy, R, glow, dsc)
        drawRingB(c, cx, cy, R, glow, ratio, dsc, false)
        c.restore()

        drawPulses(c, cx, cy, R)
        drawRipple(c)

        // vignette
        pFill.shader = vignette
        c.drawRect(0f, 0f, w, h, pFill)
        pFill.shader = null

        drawCenterText(c, cx, cy, R)
        drawChrome(c, w, h, cx, cy, R, ep)

        if (attached) postInvalidateOnAnimation()
    }

    // distant galaxies: x, y (fraction of the screen), size (dp), tilt (deg), brightness
    private val gal = arrayOf(
        floatArrayOf(0.13f, 0.13f, 34f, -25f, 0.9f),
        floatArrayOf(0.87f, 0.21f, 26f, 20f, 0.8f),
        floatArrayOf(0.09f, 0.60f, 22f, 35f, 0.7f),
        floatArrayOf(0.91f, 0.68f, 30f, -40f, 0.85f),
        floatArrayOf(0.68f, 0.90f, 20f, 10f, 0.65f),
        floatArrayOf(0.30f, 0.84f, 16f, -15f, 0.55f)
    )
    // dust clouds: x, y, size (screen widths), brightness
    private val dust = arrayOf(
        floatArrayOf(0.2f, 0.3f, 0.7f, 1.0f),
        floatArrayOf(0.85f, 0.55f, 0.6f, 0.8f),
        floatArrayOf(0.4f, 0.85f, 0.8f, 0.7f)
    )
    // soft blobs drawn at unit size and scaled when drawn
    private val galShader = RadialGradient(0f, 0f, 1f,
        intArrayOf(withA(WARM, 0.75f), withA(WARM, 0.28f), withA(WARM, 0.07f), 0x00FFFFFF),
        floatArrayOf(0f, 0.12f, 0.45f, 1f), Shader.TileMode.CLAMP)
    private val dustShader = RadialGradient(0f, 0f, 1f,
        intArrayOf(withA(WARM, 0.055f), withA(WARM, 0.025f), 0x00FFFFFF),
        floatArrayOf(0f, 0.5f, 1f), Shader.TileMode.CLAMP)

    /** Deep space: faint dust clouds, small distant galaxies and many stars in layers that drift slowly. */
    private fun drawStars(c: Canvas, w: Float, h: Float) {
        val moving = !reduced

        // dust clouds, breathing very slowly
        if (quality > 0.4f) {
            pFill.shader = dustShader
            for (i in dust.indices) {
                val q = dust[i]
                val br = q[3] * (0.8f + 0.2f * sin(t * 0.12f + i * 2f))
                pFill.alpha = (255 * br).toInt().coerceIn(0, 255)
                val sz = w * q[2]
                c.save()
                c.translate(q[0] * w, q[1] * h)
                c.scale(sz, sz * 0.6f)
                c.drawCircle(0f, 0f, 1f, pFill)
                c.restore()
            }
        }

        // galaxies: a soft tilted ellipse with a bright core
        pFill.shader = galShader
        val ng = if (quality > 0.4f) gal.size else 3
        for (i in 0 until ng) {
            val g = gal[i]
            val sz = dp(g[2])
            pFill.alpha = (255 * g[4] * (0.85f + 0.15f * sin(t * 0.3f + i))).toInt().coerceIn(0, 255)
            c.save()
            c.translate(g[0] * w, g[1] * h)
            c.rotate(g[3] + (if (moving) t * 0.4f else 0f))
            c.scale(sz, sz * 0.32f)
            c.drawCircle(0f, 0f, 1f, pFill)
            c.restore()
        }
        pFill.shader = null

        // stars
        pFill.color = WARM
        val n = (STARS * min(1f, quality + 0.3f)).toInt()
        for (i in 0 until n) {
            val d = sd[i]
            val drift = if (moving) t * 0.0025f * (0.3f + d) else 0f      // near stars move a little faster
            val x = (((sx[i] + drift) % 1f) * w)
            val y = sy[i] * h
            val tw = 0.5f + 0.5f * sin(t * sw[i] + sp[i])
            val near = d * d
            val rr = dp(0.35f + 0.95f * near)
            pFill.alpha = ((0.12f + 0.55f * d) * (0.45f + 0.55f * tw) * 255).toInt().coerceIn(0, 255)
            c.drawCircle(x, y, rr, pFill)
            if (d > 0.93f && quality > 0.4f) {            // a few bright stars get a soft halo
                pFill.alpha = (255 * 0.10f * (0.5f + 0.5f * tw)).toInt()
                c.drawCircle(x, y, rr * 3.6f, pFill)
            }
        }
        pFill.alpha = 255
    }

    // ----- the black hole: a black sphere, a halo ring and a flat ring, both made of fine strands ----------

    private val nA = 24                       // strands of the halo ring (wraps around the sphere)
    private val nB = 24                       // strands of the flat ring (wide, seen from the side)
    private val aAng = FloatArray(nA) { rnd.nextFloat() * 360f }                 // spin angle of every strand (deg)
    private val aSpd = FloatArray(nA) { 0.55f + rnd.nextFloat() * 0.9f }         // strands spin at slightly different rates
    private val aEcc = FloatArray(nA) { rnd.nextFloat() * 0.14f }                // how oval a strand is
    private val aOff = FloatArray(nA) { (rnd.nextFloat() - 0.5f) * 0.06f }       // centre offset, so strands cross each other
    private val aK = FloatArray(nA) { 0.5f + 0.5f * rnd.nextFloat() }
    private val aTilt = FloatArray(nA) { (rnd.nextFloat() - 0.5f) * 16f }        // each strand leans a little, so they cross like in the picture          // brightness
    private val aW = FloatArray(nA) { 0.016f + 0.040f * rnd.nextFloat() }        // thickness (in hole radii)
    private val bAng = FloatArray(nB) { rnd.nextFloat() * 360f }
    private val bSpd = FloatArray(nB) { 0.6f + rnd.nextFloat() * 0.8f }
    private val bTilt = FloatArray(nB) { (rnd.nextFloat() - 0.5f) * 5f }         // tiny tilt per strand
    private val bRat = FloatArray(nB) { 0.90f + rnd.nextFloat() * 0.20f }
    private val bK = FloatArray(nB) { 0.5f + 0.5f * rnd.nextFloat() }
    private val bW = FloatArray(nB) { 0.020f + 0.040f * rnd.nextFloat() }
    private val wAng = FloatArray(6) { it * 61f }                                // smoke wisps
    private var spdA = 6f                                                        // deg/s, eased
    private var spdB = 9f

    /** Brightness by angle (0 deg = right, clockwise). Colour is WARM, only alpha changes. */
    private fun mkSweep(deg: FloatArray, a: FloatArray): SweepGradient =
        SweepGradient(0f, 0f, IntArray(a.size) { withA(WARM, a[it]) }, FloatArray(deg.size) { deg[it] / 360f })

    private val ringASweep = mkSweep(
        floatArrayOf(0f, 40f, 110f, 170f, 215f, 260f, 300f, 340f, 360f),
        floatArrayOf(.45f, .70f, .45f, .40f, .80f, 1f, .90f, .60f, .45f))
    private val ringBSweep = mkSweep(
        floatArrayOf(0f, 60f, 120f, 180f, 240f, 300f, 360f),
        floatArrayOf(.95f, .55f, .45f, .95f, .50f, .55f, .95f))
    private val wispSweep = mkSweep(
        floatArrayOf(0f, 25f, 70f, 110f, 360f),
        floatArrayOf(0f, 1f, .35f, 0f, 0f))

    // soft light drawn at unit size and scaled when drawn
    private val hazeA = RadialGradient(0f, 0f, 1f,
        intArrayOf(0x00FFFFFF, 0x00FFFFFF, withA(WARM, 0.30f), withA(WARM, 0.15f), withA(WARM, 0.06f), 0x00FFFFFF),
        floatArrayOf(0f, 0.45f, 0.55f, 0.66f, 0.82f, 1f), Shader.TileMode.CLAMP)
    private val hazeB = RadialGradient(0f, 0f, 1f,
        intArrayOf(0x00FFFFFF, 0x00FFFFFF, withA(WARM, 0.14f), withA(WARM, 0.22f), withA(WARM, 0.09f), 0x00FFFFFF),
        floatArrayOf(0f, 0.20f, 0.42f, 0.62f, 0.82f, 1f), Shader.TileMode.CLAMP)
    private val rimShader = RadialGradient(0f, 0f, 1f,
        intArrayOf(0x00FFFFFF, 0x00FFFFFF, withA(WARM, 0.10f), withA(WARM, 0.40f)),
        floatArrayOf(0f, 0.72f, 0.90f, 1f), Shader.TileMode.CLAMP)

    /** The ring speeds follow the measured speed (flow): slow when idle, fast on a fast connection. */
    private fun advanceRings(dt: Float) {
        val active = state == PING || state == DOWN || state == UP
        val tgtA = 6f + 170f * flow + (if (active) 10f else 0f)
        val tgtB = 9f + 250f * flow + (if (active) 14f else 0f)
        val k = 1f - exp(-dt * 2.2f)                       // eased, so a speed change never jerks
        spdA += (tgtA - spdA) * k
        spdB += (tgtB - spdB) * k
        if (reduced) return
        for (j in 0 until nA) aAng[j] = (aAng[j] - dt * spdA * aSpd[j]) % 360f       // halo ring turns one way
        for (j in 0 until nB) bAng[j] = (bAng[j] + dt * spdB * bSpd[j]) % 360f       // flat ring turns the other way
        for (i in wAng.indices) wAng[i] = (wAng[i] + dt * (3f + 1.5f * i + 0.08f * spdA) * (if (i % 2 == 0) 1f else -1f)) % 360f
    }

    /** Light haze around the sphere, a flat haze along the ring and a few slow wisps of smoke. */
    private fun drawHaze(c: Canvas, cx: Float, cy: Float, R: Float, glow: Float, ratio: Float, dsc: Float) {
        val lvl = (0.55f + 0.45f * glow).coerceIn(0f, 1.2f)
        val br = 0.9f + 0.1f * sin(t * 0.5f)

        pFill.shader = hazeA
        pFill.alpha = (255 * lvl * br).toInt().coerceIn(0, 255)
        c.save()
        c.translate(cx, cy)
        c.scale(R * 2.1f * dsc, R * 2.1f * dsc)
        c.drawCircle(0f, 0f, 1f, pFill)
        c.restore()

        pFill.shader = hazeB
        pFill.alpha = (255 * lvl * (0.92f + 0.08f * sin(t * 0.7f + 1f))).toInt().coerceIn(0, 255)
        c.save()
        c.translate(cx, cy + R * 0.20f)
        c.scale(R * 3.0f * dsc, R * 3.0f * dsc * ratio * 1.35f)
        c.drawCircle(0f, 0f, 1f, pFill)
        c.restore()
        pFill.shader = null
        pFill.alpha = 255

        if (quality > 0.4f) {
            pLine.shader = wispSweep
            pLine.strokeCap = Paint.Cap.BUTT
            for (i in wAng.indices) {
                val r = R * (1.45f + 0.22f * i) * dsc
                val a = (0.035f + 0.012f * (i % 3)) * (0.7f + 0.3f * sin(t * 0.4f + i * 1.9f)) * lvl
                c.save()
                c.translate(cx, cy)
                c.rotate(wAng[i])
                c.scale(1f, 0.78f + 0.04f * i)
                oval.set(-r, -r, r, r)
                pLine.strokeWidth = R * (0.40f + 0.07f * i)
                pLine.alpha = (255 * a).toInt().coerceIn(0, 255)
                c.drawOval(oval, pLine)
                pLine.strokeWidth = R * (0.18f + 0.03f * i)
                pLine.alpha = (255 * a * 1.4f).toInt().coerceIn(0, 255)
                c.drawOval(oval, pLine)
                c.restore()
            }
            pLine.shader = null
            pLine.strokeCap = Paint.Cap.ROUND
            pLine.alpha = 255
        }
    }

    /** The halo ring: the light bent around the sphere. Many thin ovals, each turning at its own rate, so they slide over each other. */
    private fun drawRingA(c: Canvas, cx: Float, cy: Float, R: Float, glow: Float, dsc: Float) {
        val lvl = (0.65f + 0.35f * glow + 0.3f * coreK).coerceIn(0f, 1.4f)
        pLine.shader = ringASweep
        pLine.strokeCap = Paint.Cap.BUTT

        if (quality > 0.4f) {                                   // soft glow under the strands
            for (g in 0 until 5) {
                val r = R * (1.28f - 0.05f * g) * dsc
                c.save()
                c.translate(cx, cy)
                c.rotate(aAng[g])
                oval.set(-r, -r, r, r)
                pLine.strokeWidth = R * (0.42f - 0.05f * g)
                pLine.alpha = (255 * (0.05f + 0.025f * g) * lvl).toInt().coerceIn(0, 255)
                c.drawOval(oval, pLine)
                c.restore()
            }
        }

        val n = if (quality > 0.4f) nA else 8
        for (j in 0 until n) {
            val f = j / (n - 1f)
            val e = 1f - aEcc[j] * (0.3f + 0.7f * f)
            val r = R * (1.03f + 0.32f * f) * dsc / e           // after squashing by e the short side is still outside the sphere
            val q = (f - 0.35f) / 0.60f
            val prof = exp(-q * q)
            val shimmer = 0.86f + 0.14f * sin(t * 0.9f + j * 1.7f)
            c.save()
            c.translate(cx + aOff[j] * R, cy + R * 0.05f)
            c.rotate(aTilt[j])
            c.scale(1f, e)
            c.rotate(aAng[j])
            oval.set(-r, -r, r, r)
            pLine.strokeWidth = R * aW[j]
            pLine.alpha = (255 * (0.25f + 0.75f * prof) * aK[j] * shimmer * lvl).toInt().coerceIn(0, 255)
            c.drawOval(oval, pLine)
            c.restore()
        }
        pLine.shader = null
        pLine.strokeCap = Paint.Cap.ROUND
        pLine.alpha = 255
    }

    /**
     * The flat ring seen from the side. Every strand is a circle in the ring's plane that is squashed ([ratio]) and turned
     * in that plane ([bAng]), so the bright parts travel around it. back = half behind the sphere, otherwise the half in front.
     */
    private fun drawRingB(c: Canvas, cx: Float, cy: Float, R: Float, glow: Float, ratio: Float, dsc: Float, back: Boolean) {
        val lvl = (0.65f + 0.35f * glow + 0.3f * coreK).coerceIn(0f, 1.4f)
        val sideK = if (back) 0.95f else 0.80f
        val cyD = cy + R * 0.20f
        val a0 = if (back) 180f else 0f
        pLine.shader = ringBSweep
        pLine.strokeCap = Paint.Cap.BUTT

        if (quality > 0.4f) {                                   // soft glow under the strands
            for (g in 0 until 6) {
                val r = R * (1.35f + 0.22f * g) * dsc
                c.save()
                c.translate(cx, cyD)
                c.scale(1f, ratio * 1.08f)
                c.rotate(bAng[g])
                oval.set(-r, -r, r, r)
                pLine.strokeWidth = R * (0.50f - 0.05f * g)
                pLine.alpha = (255 * (0.05f + 0.012f * g) * lvl * sideK).toInt().coerceIn(0, 255)
                c.drawArc(oval, a0 - bAng[g], 180f, false, pLine)
                c.restore()
            }
        }

        val n = if (quality > 0.4f) nB else 7
        for (j in 0 until n) {
            val f = j / (n - 1f)
            val r = R * (1.22f + 1.25f * f) * dsc
            val sy = ratio * bRat[j] * (1f - 0.20f * f)
            val q = (f - 0.42f) / 0.62f
            val prof = exp(-q * q)
            val shimmer = 0.88f + 0.12f * sin(t * 0.8f + j * 1.3f)
            c.save()
            c.translate(cx, cyD)
            c.rotate(bTilt[j])
            c.scale(1f, sy)
            c.rotate(bAng[j])
            oval.set(-r, -r, r, r)
            pLine.strokeWidth = R * bW[j]
            pLine.alpha = (255 * (0.25f + 0.75f * prof) * bK[j] * shimmer * lvl * sideK).toInt().coerceIn(0, 255)
            c.drawArc(oval, a0 - bAng[j], 180f, false, pLine)     // start angle is turned back, so the split stays horizontal
            c.restore()
        }
        pLine.shader = null
        pLine.strokeCap = Paint.Cap.ROUND
        pLine.alpha = 255
    }

    // ----- flow particles ---------------------------------------------------

    private fun drawFlow(c: Canvas, w: Float, h: Float, cx: Float, cy: Float, R: Float, dt: Float, still: Boolean) {
        val maxR = hypot(w, h) * 0.5f / R           // in hole radii
        val n = (MAXP * min(1f, 0.25f + flow * 0.9f) * quality).toInt().coerceAtLeast(18)
        val upS = state == UP
        pLine.strokeWidth = dp(1.1f)
        pLine.color = WARM
        pFill.color = WARM
        val f = 0.35f + flow * 1.3f
        for (i in 0 until n) {
            var r = pR[i]
            var a = pA[i]
            if (!still) {
                if (state == DOWN) {
                    r -= pS[i] * dt * f * (0.5f + 1.6f / r) * 1.1f
                    a += dt * f * (1.4f / r) * 0.9f
                    if (r < 1.08f) { r = 2.6f + rnd.nextFloat() * (maxR - 2.6f); a = rnd.nextFloat() * 6.2832f }
                } else if (upS) {
                    r += pS[i] * dt * f * (0.5f + r / 3f)
                    a += dt * f * (1.0f / r) * 0.7f
                    if (r > maxR) { r = 1.1f + rnd.nextFloat() * 0.5f; a = rnd.nextFloat() * 6.2832f }
                } else {
                    a += dt * 0.12f / r
                }
                pR[i] = r
                pA[i] = a
            }
            val alpha = when {
                state == DOWN -> smooth(1.05f, 1.7f, r) * (1f - smooth(maxR * 0.7f, maxR, r))
                upS -> smooth(1.05f, 1.6f, r) * (1f - smooth(maxR * 0.55f, maxR, r))
                else -> 0.35f * smooth(1.4f, 2.2f, r) * (1f - smooth(5f, 8f, r))
            }
            if (alpha <= 0.01f) continue
            val x = cx + R * r * cos(a)
            val y = cy + R * r * sin(a) * 0.82f
            if (state == DOWN || upS) {
                // short streak along the way the particle travels
                val back = if (state == DOWN) 1f else -1f
                val r2 = r + back * (0.22f + flow * 0.5f)
                val a2 = a - (if (state == DOWN) 1f else -1f) * (0.10f / r)
                val x2 = cx + R * r2 * cos(a2)
                val y2 = cy + R * r2 * sin(a2) * 0.82f
                pLine.alpha = (255 * alpha * 0.85f).toInt()
                c.drawLine(x2, y2, x, y, pLine)
            } else {
                pFill.alpha = (255 * alpha).toInt()
                c.drawCircle(x, y, dp(1f), pFill)
            }
        }
        pLine.alpha = 255
        pFill.alpha = 255
    }

    private fun drawPulses(c: Canvas, cx: Float, cy: Float, R: Float) {
        pLine.color = WARM
        for (i in puT.indices) {
            val t0 = puT[i]
            if (t0 < 0f) continue
            val dur = if (puK[i] == 0) 1.0f else if (puK[i] == 2) 1.1f else 0.9f
            val p = (t - t0) / dur
            if (p >= 1f) { puT[i] = -1f; continue }
            val rad: Float
            val a: Float
            if (puK[i] == 0) {
                rad = R * (1.1f + 2.6f * sin(Math.PI.toFloat() * p))
                a = 0.75f * (1f - 0.5f * p)
            } else if (puK[i] == 2) {
                rad = R * (1.1f + 2.8f * (1f - ease(p)))
                a = 0.45f * sin(Math.PI.toFloat() * p)
            } else {
                rad = R * (1.1f + 3.4f * ease(p))
                a = 0.55f * (1f - p)
            }
            pLine.strokeWidth = dp(1.4f)
            pLine.alpha = (255 * a).toInt()
            c.drawCircle(cx, cy, rad, pLine)
        }
        pLine.alpha = 255
    }

    private fun drawRipple(c: Canvas) {
        val p = (t - rpT) / 0.7f
        if (p < 0f || p >= 1f) return
        pLine.color = WARM
        pLine.strokeWidth = dp(1.5f)
        pLine.alpha = (130 * (1f - p)).toInt()
        c.drawCircle(rpX, rpY, dp(10f) + dp(70f) * ease(p), pLine)
        pLine.alpha = 255
    }

    // ----- text -------------------------------------------------------------

    private fun fmt(v: Double): String = when {
        v.isNaN() -> "\u2014"
        v < 10.0 -> String.format(Locale.US, "%.2f", v)
        v < 1000.0 -> String.format(Locale.US, "%.1f", v)
        else -> String.format(Locale.US, "%.0f", v)
    }

    private fun txt(c: Canvas, s: String, x: Float, y: Float, sizeDp: Float, alpha: Float, tf: Typeface, spacing: Float = 0f, col: Int = WARM) {
        pTxt.typeface = tf
        pTxt.textSize = dp(sizeDp)
        pTxt.letterSpacing = spacing
        pTxt.color = col
        pTxt.alpha = (255 * alpha.coerceIn(0f, 1f)).toInt()
        c.drawText(s, x, y, pTxt)
    }

    /** Fits the number inside the hole. */
    private fun bigNumber(c: Canvas, s: String, cx: Float, y: Float, R: Float, alpha: Float) {
        var size = R * 0.62f / d
        pTxt.typeface = tfLight
        pTxt.letterSpacing = 0f
        while (size > 12f) {
            pTxt.textSize = dp(size)
            if (pTxt.measureText(s) <= R * 1.55f) break
            size -= 2f
        }
        txt(c, s, cx, y, size, alpha, tfLight)
    }

    private fun drawCenterText(c: Canvas, cx: Float, cy0: Float, R: Float) {
        val cy = cy0 + R * 0.26f   // lower the text so it sits in the middle of the hole
        val small = max(9f, min(11f, R * 0.17f / d))
        when (state) {
            IDLE -> {
                bigNumber(c, "GO", cx, cy + R * 0.02f, R, 1f)
                txt(c, tr("st_tap"), cx, cy - R * 0.58f, small, 0.6f, tfMed, 0.2f)
            }
            PING -> {
                txt(c, tr("st_ping"), cx, cy - R * 0.58f, small, 0.65f, tfMed, 0.22f)
                bigNumber(c, if (liveVal > 0.0) String.format(Locale.US, "%.0f", shown) else "\u2026", cx, cy + R * 0.02f, R, 1f)
                txt(c, "ms", cx, cy + R * 0.30f, small + 1f, 0.6f, tfReg, 0.1f)
            }
            DOWN, UP -> {
                txt(c, tr(if (state == DOWN) "st_down" else "st_up"), cx, cy - R * 0.58f, small, 0.65f, tfMed, 0.22f)
                bigNumber(c, fmt(shown), cx, cy + R * 0.02f, R, 1f)
                txt(c, "Mbps", cx, cy + R * 0.30f, small + 1f, 0.6f, tfReg, 0.1f)
            }
            DONE -> {
                txt(c, tr("st_down"), cx, cy - R * 0.58f, small, 0.65f, tfMed, 0.22f)
                bigNumber(c, fmt(downMbps), cx, cy + R * 0.02f, R, 1f)
                txt(c, "Mbps", cx, cy + R * 0.30f, small + 1f, 0.6f, tfReg, 0.1f)
            }
            ERROR -> {
                bigNumber(c, "!", cx, cy + R * 0.05f, R, 1f)
            }
        }
    }

    private fun wrap(c: Canvas, s: String, cx: Float, y0: Float, maxW: Float, sizeDp: Float, alpha: Float, tf: Typeface): Float {
        pTxt.typeface = tf
        pTxt.textSize = dp(sizeDp)
        pTxt.letterSpacing = 0f
        val words = s.split(" ")
        var line = StringBuilder()
        var y = y0
        val step = dp(sizeDp) * 1.35f
        for (wd in words) {
            val test = if (line.isEmpty()) wd else "$line $wd"
            if (pTxt.measureText(test) > maxW && line.isNotEmpty()) {
                txt(c, line.toString(), cx, y, sizeDp, alpha, tf)
                y += step
                line = StringBuilder(wd)
            } else line = StringBuilder(test)
        }
        if (line.isNotEmpty()) { txt(c, line.toString(), cx, y, sizeDp, alpha, tf); y += step }
        return y
    }

    private fun glassPill(c: Canvas, r: RectF, press: Float, alpha: Float = 1f) {
        val rad = r.height() / 2f
        pFill.shader = LinearGradient(0f, r.top, 0f, r.bottom,
            withA(Color.WHITE, (0.20f + 0.10f * press) * alpha), withA(Color.WHITE, (0.06f + 0.06f * press) * alpha), Shader.TileMode.CLAMP)
        c.drawRoundRect(r, rad, rad, pFill)
        pFill.shader = null
        pLine.shader = null
        pLine.color = Color.WHITE
        pLine.strokeWidth = dp(1f)
        pLine.alpha = (255 * 0.26f * alpha).toInt()
        c.drawRoundRect(r, rad, rad, pLine)
        pLine.alpha = 255
    }

    private fun drawChrome(c: Canvas, w: Float, h: Float, cx: Float, cy: Float, R: Float, ep: Float) {
        // title (going back is done with the phone's own back gesture / button)
        txt(c, up(tr("speed")), cx, dp(14f) + dp(26f), 13f, 0.85f, tfMed, 0.22f)

        val running = state == PING || state == DOWN || state == UP
        val belowHole = cy + R * 2.45f

        if (state != DONE) {
            // steps
            val labels = arrayOf(tr("st_ping"), tr("st_down"), tr("st_up"))
            val vals = arrayOf(
                if (pingMs.isNaN()) "" else String.format(Locale.US, "%.0f ms", pingMs),
                if (downMbps.isNaN()) "" else fmt(downMbps),
                if (upMissing) "\u2014" else if (upMbps.isNaN()) "" else fmt(upMbps)
            )
            val colW = min(w / 3.3f, dp(116f))
            val y0 = belowHole
            for (i in 0..2) {
                val x = cx + (i - 1) * colW
                val cur = running && state == i + 1
                val done = vals[i].isNotEmpty()
                txt(c, labels[i], x, y0, 10.5f, if (cur) 1f else if (done) 0.7f else 0.38f, tfMed, 0.18f)
                txt(c, vals[i], x, y0 + dp(22f), 15f, 0.92f, tfLight)
            }
            // progress line
            val frac = (when (state) {
                PING -> 0.0f
                DOWN -> 1f + stageProgress
                UP -> 2f + stageProgress
                else -> 0f
            }) / 3f
            val pw = colW * 3f - dp(20f)
            val py = y0 + dp(40f)
            pLine.color = WARM
            pLine.strokeWidth = dp(2f)
            pLine.alpha = 40
            c.drawLine(cx - pw / 2f, py, cx + pw / 2f, py, pLine)
            if (running || state == DONE) {
                val pingFrac = if (state == PING) 0.33f * ((t * 0.7f) % 1f) else 0f
                pLine.alpha = 230
                c.drawLine(cx - pw / 2f, py, cx - pw / 2f + pw * max(frac, pingFrac), py, pLine)
            }
            pLine.alpha = 255

            // status / hint / error
            var y = py + dp(30f)
            when (state) {
                IDLE -> wrap(c, tr("st_note"), cx, y, w - dp(56f), 11f, 0.5f, tfReg)
                PING -> txt(c, tr("st_s1"), cx, y, 12.5f, 0.7f, tfReg, 0.04f)
                DOWN -> txt(c, tr("st_s2"), cx, y, 12.5f, 0.7f, tfReg, 0.04f)
                UP -> txt(c, tr("st_s3"), cx, y, 12.5f, 0.7f, tfReg, 0.04f)
                ERROR -> wrap(c, tr(if (errCode == 2) "st_err2" else "st_err1"), cx, y, w - dp(56f), 13f, 0.8f, tfReg)
            }

            // Onair / Orbit logo in the free space above the button
            if (logoK > 0.01f) drawLogo(c, cx, py + dp(78f), h - dp(86f) - dp(10f))

            // main button
            val bw = dp(190f)
            val bh = dp(52f)
            val by = h - dp(86f)
            mainBtn.set(cx - bw / 2f, by, cx + bw / 2f, by + bh)
            val pr2 = if (pressed == 2) 1f else 0f
            c.save()
            val sc = 1f - 0.05f * pr2 * pressT
            c.scale(sc, sc, mainBtn.centerX(), mainBtn.centerY())
            glassPill(c, mainBtn, pr2 * pressT)
            txt(c, tr(if (running) "st_stop" else if (state == ERROR) "st_again" else "st_start"), mainBtn.centerX(), mainBtn.centerY() + dp(5f), 14f, 1f, tfMed, 0.2f)
            c.restore()
        } else {
            drawResult(c, w, h, cx, ep)
        }
    }

    // ----- logo: Onair and Orbit take turns; the ring stays, the light streak sweeps across and the word changes

    private fun logoBand(c: Canvas, bm: Bitmap, from: Float, to: Float, alpha: Float) {
        if (alpha <= 0.003f) return
        logoSrc.set(0, (bm.height * from).toInt(), bm.width, (bm.height * to).toInt())
        val lift = if (from >= LOGO_SPLIT) logoDst.height() * WORD_LIFT else 0f
        logoBandR.set(logoDst.left, logoDst.top + logoDst.height() * from - lift, logoDst.right, logoDst.top + logoDst.height() * to - lift)
        pLogo.alpha = (255 * alpha.coerceIn(0f, 1f)).toInt()
        c.drawBitmap(bm, logoSrc, logoBandR, pLogo)
    }

    /** The ring part of a logo, shown only on one side of a soft vertical edge at [e] (0..1 across the picture). */
    private fun logoMark(c: Canvas, bm: Bitmap, alpha: Float, e: Float, keepLeft: Boolean) {
        val l = logoDst.left
        val r = logoDst.right
        val bt = logoDst.top + logoDst.height() * LOGO_SPLIT
        val sv = c.saveLayer(l, logoDst.top, r, bt, null)
        logoBand(c, bm, 0f, LOGO_SPLIT, alpha)
        val x0 = (e - 0.15f).coerceIn(0f, 1f)
        val x1 = (e + 0.15f).coerceIn(0f, 1f)
        val cols = if (keepLeft) intArrayOf(-1, -1, 0, 0) else intArrayOf(0, 0, -1, -1)
        pMask.shader = LinearGradient(l, 0f, r, 0f, cols, floatArrayOf(0f, x0, x1, 1f), Shader.TileMode.CLAMP)
        c.drawRect(l, logoDst.top, r, bt, pMask)
        pMask.shader = null
        c.restoreToCount(sv)
    }

    private fun drawLogo(c: Canvas, cx: Float, top: Float, bottom: Float) {
        val a = logoA ?: return           // Onair
        val b = logoB ?: return           // Orbit
        val hL = min(bottom - top, dp(96f))
        if (hL < dp(52f)) return
        val wL = hL * 1.25f
        val ty = top + (bottom - top - hL) / 2f + hL * 0.04f
        logoDst.set(cx - wL / 2f, ty, cx + wL / 2f, ty + hL)

        val hold = 2.5f                   // the logo stays still for this long
        val change = 2.2f                 // the change takes this long (slower = smoother)
        val period = hold + change        // seconds for one turn
        val n = (logoT / period).toInt()
        val q = ((logoT - n * period - hold) / change).coerceIn(0f, 1f)
        val p = q * q * q * (q * (q * 6f - 15f) + 10f)   // extra-soft start and end
        val toOrbit = n % 2 == 0
        val af = logoK

        if (p <= 0f) {
            val bm = if (toOrbit) a else b
            logoBand(c, bm, 0f, LOGO_SPLIT, af)
            logoBand(c, bm, LOGO_SPLIT, 1f, af)
            return
        }

        val inB = if (toOrbit) b else a
        val outB = if (toOrbit) a else b

        // soft flash behind the ring while it changes
        val gl = sin(Math.PI.toFloat() * p) * 0.8f * af
        if (gl > 0.01f) {
            val rg = hL * 0.62f
            pFill.shader = logoGlow
            pFill.alpha = (255 * gl).toInt().coerceIn(0, 255)
            c.save()
            c.translate(cx, ty + hL * 0.3625f)
            c.scale(rg, rg)
            c.drawCircle(0f, 0f, 1f, pFill)
            c.restore()
            pFill.shader = null
            pFill.alpha = 255
        }

        // ring + streak: the new one sweeps in from the left, the old one is wiped out the same way
        val e = lerp(-0.2f, 1.2f, p)
        logoMark(c, outB, af, e, false)
        logoMark(c, inB, af, e, true)

        // word: the old one grows a little and fades, the new one settles in
        val wy = ty + hL * (0.8f - WORD_LIFT)
        c.save()
        val so = 1f + 0.06f * p
        c.scale(so, so, cx, wy)
        logoBand(c, outB, LOGO_SPLIT, 1f, af * (1f - smooth(0f, 0.7f, p)))
        c.restore()
        c.save()
        val si = 0.94f + 0.06f * p
        c.scale(si, si, cx, wy)
        logoBand(c, inB, LOGO_SPLIT, 1f, af * smooth(0.3f, 1f, p))
        c.restore()
    }

    private fun drawResult(c: Canvas, w: Float, h: Float, cx: Float, ep: Float) {
        val panelH = min(h * 0.5f, dp(300f))
        val py = lerp(h, h - panelH - dp(14f), ep)
        rect.set(dp(14f), py, w - dp(14f), py + panelH)
        // frosted look: translucent fill, bright top edge, thin border
        pFill.shader = LinearGradient(0f, rect.top, 0f, rect.bottom, 0x30FFFFFF, 0x0DFFFFFF, Shader.TileMode.CLAMP)
        c.drawRoundRect(rect, dp(26f), dp(26f), pFill)
        pFill.shader = null
        pLine.color = Color.WHITE
        pLine.strokeWidth = dp(1f)
        pLine.alpha = 55
        c.drawRoundRect(rect, dp(26f), dp(26f), pLine)
        pLine.alpha = 255

        val a0 = smooth(0.35f, 0.8f, panelT)
        val rating = when {
            downMbps >= 50.0 -> "st_r4"
            downMbps >= 20.0 -> "st_r3"
            downMbps >= 5.0 -> "st_r2"
            else -> "st_r1"
        }
        val video = when {
            downMbps >= 25.0 -> "st_v4k"
            downMbps >= 8.0 -> "st_vhd"
            downMbps >= 4.0 -> "st_v720"
            downMbps >= 1.5 -> "st_vsd"
            else -> "st_vlow"
        }
        var y = rect.top + dp(34f)
        txt(c, tr(rating), cx, y, 20f, a0, tfMed)
        y += dp(22f)
        txt(c, tr(video), cx, y, 12f, a0 * 0.62f, tfReg)

        val colW = (rect.width() - dp(24f)) / 3f
        val x0 = rect.left + dp(12f) + colW / 2f
        val ys = y + dp(50f)
        val heads = arrayOf(tr("st_ping"), tr("st_down"), tr("st_up"))
        val nums = arrayOf(
            if (pingMs.isNaN()) "\u2014" else String.format(Locale.US, "%.0f", pingMs),
            fmt(downMbps),
            if (upMissing || upMbps.isNaN()) "\u2014" else fmt(upMbps)
        )
        val units = arrayOf("ms", "Mbps", "Mbps")
        for (i in 0..2) {
            val a = smooth(0.45f + i * 0.12f, 0.85f + i * 0.1f, panelT)
            val x = x0 + i * colW
            txt(c, heads[i], x, ys - dp(24f), 10.5f, 0.55f * a, tfMed, 0.18f)
            var sz = 26f
            pTxt.typeface = tfLight
            pTxt.letterSpacing = 0f
            while (sz > 14f) { pTxt.textSize = dp(sz); if (pTxt.measureText(nums[i]) <= colW - dp(6f)) break; sz -= 1.5f }
            txt(c, nums[i], x, ys + dp(4f), sz, a, tfLight)
            txt(c, units[i], x, ys + dp(24f), 11f, 0.5f * a, tfReg)
        }
        val info = StringBuilder()
        if (!jitterMs.isNaN()) info.append(tr("st_jitter")).append(' ').append(String.format(Locale.US, "%.0f ms", jitterMs))
        if (usedBytes > 0) {
            if (info.isNotEmpty()) info.append("  \u00B7  ")
            info.append(tr("st_data")).append(' ').append(String.format(Locale.US, "%.0f MB", usedBytes / 1e6))
        }
        var yi = ys + dp(52f)
        txt(c, info.toString(), cx, yi, 11.5f, 0.55f * a0, tfReg)
        if (upMissing) txt(c, tr("st_noup"), cx, yi + dp(18f), 11f, 0.5f * a0, tfReg)

        val bw = dp(190f)
        val bh = dp(50f)
        val by = rect.bottom - bh - dp(18f)
        mainBtn.set(cx - bw / 2f, by, cx + bw / 2f, by + bh)
        val pr = if (pressed == 2) 1f else 0f
        c.save()
        val sc = 1f - 0.05f * pr * pressT
        c.scale(sc, sc, mainBtn.centerX(), mainBtn.centerY())
        glassPill(c, mainBtn, pr * pressT, a0)
        txt(c, tr("st_again"), mainBtn.centerX(), mainBtn.centerY() + dp(5f), 14f, a0, tfMed, 0.2f)
        c.restore()
    }

    // ----------------------------------------------------------------- touch

    override fun onTouchEvent(e: MotionEvent): Boolean {
        val x = e.x
        val y = e.y
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                rpX = x; rpY = y; rpT = t           // the ripple starts where the finger is
                pressed = when {
                    closeR.contains(x, y) -> 1
                    mainBtn.contains(x, y) -> 2
                    inHole(x, y) -> 3
                    else -> 0
                }
                if (pressed != 0) { buzz(); pressT = 0f }
            }
            MotionEvent.ACTION_UP -> {
                val was = pressed
                pressed = 0
                val still = when (was) {
                    1 -> closeR.contains(x, y)
                    2 -> mainBtn.contains(x, y)
                    3 -> inHole(x, y)
                    else -> false
                }
                if (still) when (was) {
                    1 -> onClose()
                    2 -> if (engine.running) stopTest() else startTest()
                    3 -> if (!engine.running) startTest()
                }
            }
            MotionEvent.ACTION_CANCEL -> pressed = 0
        }
        return true
    }

    private fun inHole(x: Float, y: Float): Boolean {
        val w = width.toFloat()
        val h = height.toFloat()
        val R = min(w * 0.2f, h * 0.115f) * lerp(1f, 0.8f, ease(panelT))
        val cy = lerp(dp(10f) + (h - dp(10f)) * 0.36f, dp(10f) + (h - dp(10f)) * 0.30f, ease(panelT))
        return hypot(x - w / 2f, y - cy) < R * 1.5f
    }
}
