package com.onair.tv

import android.content.Intent
import android.os.Bundle
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import org.json.JSONObject

/** Hosts the old Onair 2.0 browser (BrowserOverlay) inside the Flutter app. */
class BrowserActivity : ComponentActivity() {
    private lateinit var browser: BrowserOverlay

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
        browser.release()
        super.onDestroy()
    }
}
