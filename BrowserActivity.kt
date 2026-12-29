package com.onair.tv

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebView
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import org.json.JSONObject

/** Hosts the old Onair 2.0 browser (BrowserOverlay) inside the Flutter app. */
class BrowserActivity : ComponentActivity() {
    private lateinit var browser: BrowserOverlay
    private val verifyHandler = Handler(Looper.getMainLooper())
    private var verifyPoll: Runnable? = null
    private var verifyChallengeSeen = false
    private var verifyCleanStreak = 0
    private var verifyStartedAt = 0L
    private var verifyClosed = false

    private fun findWebView(v: View): WebView? {
        if (v is WebView) return v
        if (v is ViewGroup) {
            for (i in 0 until v.childCount) {
                findWebView(v.getChildAt(i))?.let { return it }
            }
        }
        return null
    }

    /**
     * Verify auto-close (Ruposh 2026-12-30): poll the page
     * while the user solves the human check by hand (never
     * bypassed). Success = same host, document complete, no
     * challenge markers (title / turnstile / recaptcha /
     * hcaptcha / challenge-form / "verify you are human"),
     * real body text — twice in a row after a challenge was
     * seen, or three times when no wall ever appeared (site
     * already cleared). Then flush clearance cookies and
     * finish: Flutter resumes and its return auto-recheck +
     * reload runs. Manual back still works any time; polling
     * stops after 10 minutes either way.
     */
    private fun armVerifyAutoClose(targetUrl: String) {
        val targetHost = try {
            Uri.parse(targetUrl).host?.lowercase().orEmpty()
        } catch (_: Throwable) { "" }
        if (targetHost.isEmpty()) return
        verifyStartedAt = System.currentTimeMillis()
        val poll = object : Runnable {
            override fun run() {
                if (verifyClosed || isFinishing || isDestroyed) return
                if (System.currentTimeMillis() - verifyStartedAt >
                    10 * 60 * 1000L) return
                verifyHandler.postDelayed(this, 1500)
                val web = findWebView(browser) ?: return
                val url = web.url ?: return
                val host = try {
                    Uri.parse(url).host?.lowercase().orEmpty()
                } catch (_: Throwable) { "" }
                val sameHost = host == targetHost ||
                    host.endsWith(".$targetHost") ||
                    targetHost.endsWith(".$host")
                if (!sameHost) { verifyCleanStreak = 0; return }
                val title = (web.title ?: "").lowercase()
                if (title.contains("just a moment") ||
                    title.contains("attention required") ||
                    title.contains("security check") ||
                    title.contains("checking your browser")) {
                    verifyChallengeSeen = true
                    verifyCleanStreak = 0
                    return
                }
                try {
                    web.evaluateJavascript(
                        "(function(){try{var b=(document.body&&document.body.innerText)||'';" +
                        "var h=!!document.querySelector('iframe[src*=recaptcha],iframe[src*=hcaptcha]," +
                        "iframe[src*=turnstile],.g-recaptcha,.cf-turnstile,#challenge-form')" +
                        "||/verify (that )?you are (a )?human|are you human/i.test(b);" +
                        "return (h?'human':'clean')+'|'+document.readyState+'|'+b.length}catch(e){return 'err'}})()"
                    ) { r ->
                        if (verifyClosed || isFinishing) return@evaluateJavascript
                        val parts = (r ?: "").trim('"').split("|")
                        if (parts.size < 3) return@evaluateJavascript
                        if (parts[0] == "human") {
                            verifyChallengeSeen = true
                            verifyCleanStreak = 0
                            return@evaluateJavascript
                        }
                        val ready = parts[1] == "complete"
                        val bodyLen = parts[2].toIntOrNull() ?: 0
                        if (!ready || bodyLen < 200) {
                            verifyCleanStreak = 0
                            return@evaluateJavascript
                        }
                        val cleared = try {
                            CookieManager.getInstance().getCookie(url)
                                ?.contains("cf_clearance") == true
                        } catch (_: Throwable) { false }
                        verifyCleanStreak++
                        val need = if (verifyChallengeSeen || cleared) 2 else 3
                        if (verifyCleanStreak >= need) {
                            verifyClosed = true
                            try { CookieManager.getInstance().flush() }
                            catch (_: Throwable) {}
                            finish()
                        }
                    }
                } catch (_: Throwable) {}
            }
        }
        verifyPoll = poll
        verifyHandler.postDelayed(poll, 2000)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra("url").orEmpty()
        val hideBar = intent.getBooleanExtra("hideBar", false)
        browser = BrowserOverlay(
            this,
            android.webkit.WebSettings.getDefaultUserAgent(this).replace("; wv", ""),
            { u, ref, ua, title -> play(u, ref, ua, title) },
            { finish() }
        )
        val root = FrameLayout(this)
        root.setBackgroundColor(android.graphics.Color.BLACK)
        root.addView(browser, FrameLayout.LayoutParams(-1, -1))
        // Keep the browser clear of the status bar, navigation bar and keyboard.
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val b = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            v.setPadding(b.left, b.top, b.right, b.bottom)
            WindowInsetsCompat.CONSUMED
        }
        setContentView(root)
        // autoPlay (Sports embeds): the page runs hidden, stream
        // detection finds the signed playlist, Onair's player
        // plays it — the website is never shown as the player.
        browser.configure(JSONObject().put("open", url).put("hideAddress", hideBar)
            .put("auto", intent.getBooleanExtra("autoPlay", false))
            .put("title", intent.getStringExtra("title").orEmpty()).toString())
        if (intent.getBooleanExtra("undercover", false)) browser.openUndercover()
        if (url.isNotEmpty() && !hideBar) browser.openUrl(url)
        // Verify detour: back returns straight to the caller page
        // (Adult/detail), never the browser start page — otherwise
        // the Flutter lifecycle never resumes and the Verify chip
        // is never rechecked/cleared. Flush clearance cookies first.
        val returnToCaller = intent.getBooleanExtra("returnToCaller", false)
        if (intent.getBooleanExtra("verifyAutoClose", false)) {
            armVerifyAutoClose(url)
        }
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (returnToCaller) {
                    try { android.webkit.CookieManager.getInstance().flush() } catch (_: Throwable) {}
                    finish()
                } else browser.handleBack()
            }
        })
    }

    private fun play(url: String, ref: String, ua: String, title: String) {
        // Handshake-bound playlists (DAMITV Sports) set a cookie
        // on the stream host while the embed page runs; the
        // native player needs it too, scoped to that host by
        // PlayerActivity's header filter.
        val headers = HashMap(mapOf("User-Agent" to ua))
        try {
            android.webkit.CookieManager.getInstance().getCookie(url)
                ?.takeIf { it.isNotBlank() }
                ?.let { headers["Cookie"] = it }
        } catch (_: Throwable) {}
        startActivity(Intent(this, PlayerActivity::class.java)
            .putStringArrayListExtra("urls", arrayListOf(url))
            .putStringArrayListExtra("names", arrayListOf(title))
            .putExtra("index", 0)
            .putExtra("referer", ref)
            .putExtra("headers", headers))
    }

    override fun onPause() {
        try { android.webkit.CookieManager.getInstance().flush() } catch (_: Throwable) {}
        browser.onHostPause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        browser.onHostResume()
    }

    override fun onDestroy() {
        verifyPoll?.let { verifyHandler.removeCallbacks(it) }
        browser.release()
        super.onDestroy()
    }
}
