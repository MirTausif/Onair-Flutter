package com.onair.tv

import android.app.Activity
import android.app.AlertDialog
import android.app.DownloadManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.ActivityInfo
import android.webkit.WebStorage
import android.widget.PopupMenu
import org.json.JSONArray
import org.json.JSONObject
import android.content.Context
import android.os.Build
import android.os.Environment
import android.webkit.CookieManager
import android.webkit.URLUtil
import android.widget.Toast
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.Message
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.text.InputType
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import java.io.ByteArrayInputStream
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout

class BrowserActivity : Activity() {
    private lateinit var web: WebView
    private lateinit var page: LinearLayout
    private var fullView: View? = null
    private var fullCallback: WebChromeClient.CustomViewCallback? = null
    // Fullscreen (hideBar embed or HTML5 custom view) forces sensor
    // landscape + immersive, like PlayerActivity; the orientation and
    // system UI from before are restored on exit. embedFull stays
    // fullscreen for the activity's whole life, so an HTML5 exit
    // inside it must not drop back to portrait.
    private var embedFull = false
    private var fullSaved = false
    private var prevOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    private var prevSystemUi = 0
    // BrowsOn (old BrowserOverlay.kt): Undercover = private tab, no
    // history/bookmarks saved, cookies+storage of visited sites wiped
    // on close. No androidx.webkit multi-profile in this build, so the
    // old ucWipe() fallback path is used (shared profile while open).
    private var undercover = false
    // Written from shouldInterceptRequest (background threads) and
    // read on close: synchronized set, snapshot before iterating.
    private val ucHosts = java.util.Collections.synchronizedSet(HashSet<String>())
    private var adsOn = true
    private var darkOn = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Predictive back (API 33+ opt-in / Android 15 target-35
        // default): onBackPressed is not called there, the default
        // callback would just finish -- losing fullscreen exit and
        // WebView history back. Same handler, both paths; on older
        // Android the callback is never invoked and legacy runs.
        if (Build.VERSION.SDK_INT >= 33) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                android.window.OnBackInvokedCallback { handleBack() })
        }
        val address = EditText(this).apply {
            setSingleLine()
            hint = "Search or type address"
            setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY)
            imeOptions = EditorInfo.IME_ACTION_GO
            setSelectAllOnFocus(true)
        }
        // Fullscreen embed mode (Kick / player pages): no URL bar, no chrome.
        val rawUrl = intent.getStringExtra("url") ?: "https://www.google.com"
        val startUrl = if (rawUrl.startsWith("http://") ||
            rawUrl.startsWith("https://")) rawUrl else "https://www.google.com"
        val host = try { Uri.parse(startUrl).host ?: "" } catch (e: Exception) { "" }
        val hideBar = intent.getBooleanExtra("hideBar", false) ||
            host == "kick.com" || host.endsWith(".kick.com")
        // Undercover stays undercover even fullscreen: dropping it for
        // hideBar silently saved history and never wiped cookies.
        undercover = intent.getBooleanExtra("undercover", false)
        val prefs = getSharedPreferences("browser", MODE_PRIVATE)
        // getBoolean ClassCasts on a wrong-typed stored value.
        fun prefBool(k: String, def: Boolean = false) =
            try { prefs.getBoolean(k, def) }
            catch (e: Exception) { def }
        // Adblocker ON by default (Ruposh); a saved OFF still wins.
        adsOn = prefBool("ads", true)
        darkOn = prefBool("dark")
        // Browser-home toggles write string 1/0 to "onair" prefs
        // (browserAds/browserDark/browserDesktop); honour those too,
        // otherwise the home toggles silently did nothing.
        try {
            val home = getSharedPreferences("onair", MODE_PRIVATE)
            fun homeBool(k: String) = try {
                home.getString(k, null) == "1"
            } catch (e: Exception) { false }
            if (home.contains("browserAds")) adsOn = homeBool("browserAds")
            if (home.contains("browserDark")) darkOn = homeBool("browserDark")
            if (home.contains("browserDesktop")) desktop = homeBool("browserDesktop")
        } catch (e: Exception) { }
        title = if (undercover) "BrowsOn · Undercover" else "BrowsOn"
        if (undercover) {
            address.hint = "Undercover — history save হবে না"
            address.inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_VARIATION_URI or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            address.imeOptions = address.imeOptions or
                EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        }
        web = try {
            WebView(this)
        } catch (e: Exception) {
            // No WebView provider on this phone: say so and leave
            // instead of crashing onCreate (lifecycle guards below
            // cover the lateinit fields from here on).
            Toast.makeText(this, "এই ফোনে browser খোলা যায়নি",
                Toast.LENGTH_SHORT).show()
            finish()
            return
        }
        web.settings.javaScriptEnabled = true
        if (desktop) {
            web.settings.userAgentString =
                "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36"
            web.settings.useWideViewPort = true
            web.settings.loadWithOverviewMode = true
        }
        if (hideBar) web.settings.mediaPlaybackRequiresUserGesture = false
        web.settings.domStorageEnabled = true
        // Popunders (window.open / target=_blank) must reach
        // onCreateWindow so Block ads can drop them; with multiple
        // windows off they hijacked this same view (ads everywhere
        // on video pages, first tap went to the ad).
        web.settings.setSupportMultipleWindows(true)
        web.settings.javaScriptCanOpenWindowsAutomatically = false
        web.settings.allowFileAccess = false
        web.settings.allowContentAccess = false
        if (undercover) web.settings.saveFormData = false
        web.webViewClient = object : WebViewClient() {
            // Block ads ON: ad/tracker subresources get an empty reply
            // (old BrowserOverlay shouldInterceptRequest, same host list).
            override fun shouldInterceptRequest(
                view: WebView, request: WebResourceRequest
            ): WebResourceResponse? {
                // Undercover wipe must cover subresource/iframe hosts
                // too (trackers, embeds), not just main-frame hosts:
                // their cookies/storage otherwise survive ucWipe().
                if (undercover && ucHosts.size < 2048) {
                    try { request.url.host?.let { ucHosts.add(it) } }
                    catch (e: Exception) { }
                }
                if (adsOn && !request.isForMainFrame &&
                    isAdHost(request.url.host ?: "")
                ) return WebResourceResponse(
                    "text/plain", "utf-8", ByteArrayInputStream(ByteArray(0))
                )
                return null
            }

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                // Block ads ON (old BrowserOverlay rule): a cross-site
                // hop the user did not really tap -- transparent ad
                // overlay, script redirect, push/social hijack -- is
                // stopped, and a known ad host is stopped even when
                // the overlay tap carried a gesture. A real tapped
                // link (hit-test target == destination) still goes.
                if (adsOn && request.isForMainFrame &&
                    request.url.scheme in listOf("http", "https")) {
                    val th = request.url.host ?: ""
                    val ch = try { Uri.parse(view.url ?: "").host ?: "" }
                        catch (e: Exception) { "" }
                    if (th.isNotEmpty() && ch.isNotEmpty() &&
                        siteOf(th) != siteOf(ch)) {
                        val tapped = try { view.hitTestResult.extra ?: "" }
                            catch (e: Exception) { "" }
                        val realLink = tapped == request.url.toString()
                        if (isAdHost(th) ||
                            (!realLink && (isPushHost(th) ||
                                !request.hasGesture()))) return true
                    }
                }
                // Only web pages: links that try to open other apps are ignored.
                return request.url.scheme !in listOf("http", "https")
            }

            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                // Do not overwrite an address the user is typing
                // while the previous page is still loading.
                if (!address.hasFocus()) address.setText(url)
                if (undercover && url.startsWith("http")) {
                    try { Uri.parse(url).host?.let { ucHosts.add(it) } }
                    catch (e: Exception) { }
                }
            }

            override fun onPageFinished(view: WebView, url: String) {
                // Undercover never writes history (old rule).
                if (!undercover && url.startsWith("http"))
                    save("history", view.title ?: url, url)
                if (darkOn) applyDark()
                if (adsOn) applyAdCss()
            }
        }
        web.webChromeClient = object : WebChromeClient() {
            // New-window requests: ad/popunder windows are dropped
            // (the video page stays), a real tapped target=_blank
            // link loads here instead of vanishing.
            override fun onCreateWindow(
                view: WebView, isDialog: Boolean,
                isUserGesture: Boolean, resultMsg: Message
            ): Boolean {
                if (!isUserGesture && adsOn) return false
                val tmp = WebView(this@BrowserActivity)
                tmp.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        v: WebView, r: WebResourceRequest
                    ): Boolean {
                        val target = r.url.toString()
                        val th = r.url.host ?: ""
                        val ch = try {
                            Uri.parse(web.url ?: "").host ?: ""
                        } catch (e: Exception) { "" }
                        val tapped = try {
                            web.hitTestResult.extra ?: ""
                        } catch (e: Exception) { "" }
                        val drop = adsOn && th.isNotEmpty() &&
                            (isAdHost(th) ||
                                (siteOf(th) != siteOf(ch) &&
                                    (isPushHost(th) || tapped != target)))
                        if (!drop && target.startsWith("http")) {
                            web.loadUrl(target)
                        }
                        try { tmp.destroy() } catch (e: Exception) { }
                        return true
                    }
                }
                val transport =
                    resultMsg.obj as WebView.WebViewTransport
                transport.webView = tmp
                resultMsg.sendToTarget()
                return true
            }

            override fun onShowCustomView(view: View, callback: CustomViewCallback) {
                // Replacing one custom view with another: stay in
                // landscape instead of flipping to portrait and back.
                if (fullView != null) leaveFullScreen(restore = false)
                fullView = view
                fullCallback = callback
                if (::page.isInitialized) page.visibility = View.GONE
                // A re-shown custom view still parented to the page
                // threw IllegalState in addView.
                (view.parent as? ViewGroup)?.removeView(view)
                (window.decorView as ViewGroup).addView(view, FrameLayout.LayoutParams(-1, -1))
                view.setBackgroundColor(Color.BLACK)
                enterFullScreen()
            }

            override fun onHideCustomView() {
                leaveFullScreen()
            }
        }
        web.setDownloadListener { url, agent, disposition, mime, _ ->
            // A download starting as the tab closes showed a dialog
            // on a finishing activity (BadToken crash).
            if (isFinishing || isDestroyed) return@setDownloadListener
            val name = try { URLUtil.guessFileName(url, disposition, mime) }
                catch (e: Exception) { "download" }
            if (!url.startsWith("http")) {
                Toast.makeText(this, "এই ধরনের ফাইল নামানো যায় না", Toast.LENGTH_SHORT).show()
            } else try { AlertDialog.Builder(this)
                .setTitle("Download?")
                .setMessage(name.take(200))
                .setNegativeButton("Cancel", null)
                .setPositiveButton("Download") { _, _ -> download(url, agent, mime, name) }
                .show() } catch (e: Exception) { /* finishing race */ }
        }
        address.setOnEditorActionListener { _, _, _ ->
            web.loadUrl(toUrl(address.text.toString().trim()))
            web.requestFocus()
            true
        }
        val bar = LinearLayout(this)
        fun button(text: String, action: () -> Unit) {
            bar.addView(Button(this).apply {
                this.text = text
                minWidth = 0
                minimumWidth = 0
                setOnClickListener { action() }
            }, LinearLayout.LayoutParams((44 * resources.displayMetrics.density).toInt(), -2))
        }
        button("✕") { finish() }
        button("‹") { if (web.canGoBack()) web.goBack() }
        button("›") { if (web.canGoForward()) web.goForward() }
        bar.addView(address, LinearLayout.LayoutParams(0, -2, 1f))
        button("↻") { web.reload() }
        button("⋮") { menu(bar.getChildAt(bar.childCount - 1)) }
        page = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            fitsSystemWindows = !hideBar
            setBackgroundColor(Color.rgb(8, 8, 8))
            if (!hideBar) addView(bar)
            addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        embedFull = hideBar
        if (hideBar) {
            // Only a small floating close button stays; Back also leaves.
            val root = FrameLayout(this)
            root.addView(page)
            root.addView(Button(this).apply {
                text = "✕"
                setTextColor(Color.WHITE)
                minWidth = 0
                minimumWidth = 0
                alpha = 0.55f
                setBackgroundColor(Color.argb(90, 0, 0, 0))
                setOnClickListener { finish() }
            }, FrameLayout.LayoutParams(-2, -2,
                android.view.Gravity.TOP or android.view.Gravity.END))
            setContentView(root)
            // Kick/player embed: landscape + immersive from the start,
            // not portrait with hidden bars.
            enterFullScreen()
        } else {
            setContentView(page)
        }
        // Process-death / recreation restore: history + current page
        // come back instead of the original start URL (a Verify/login
        // page mid-flow survives). Undercover never saves state (see
        // onSaveInstanceState), so it always starts fresh here.
        val restored = if (savedInstanceState != null && !undercover) {
            try { web.restoreState(savedInstanceState) != null }
            catch (e: Exception) { false }
        } else false
        if (!restored) web.loadUrl(startUrl)
        if (undercover && !(try { prefs.getBoolean("uc_warn_off", false) }
                catch (e: Exception) { false }) &&
            !isFinishing && !isDestroyed) {
          try {
            AlertDialog.Builder(this)
                .setTitle("Undercover")
                .setMessage("Undercover does not save your history, but your internet provider and the websites you visit can still see your activity. When you close it, its cookies and cache are removed. Files you download stay on your phone.")
                .setPositiveButton("OK", null)
                .setNegativeButton("আর দেখাবেন না") { _, _ ->
                    prefs.edit().putBoolean("uc_warn_off", true).apply()
                }
                .show()
          } catch (e: Exception) { /* warning only; tab still opens */ }
        }
    }

    private fun items(key: String): JSONArray = try {
        JSONArray(getSharedPreferences("browser", MODE_PRIVATE).getString(key, "[]"))
    } catch (e: Exception) { JSONArray() }

    // Newest first, no duplicates, at most 100.
    private fun save(key: String, title: String, url: String) {
        // A megabyte query URL was stored x100 and re-parsed on
        // every page finish (title was capped, url was not).
        if (url.length > 8192) return
        val old = items(key)
        // A page-supplied title can be megabytes; it was stored whole
        // and re-parsed on every page finish. Cap it like the count.
        val next = JSONArray().put(JSONObject().put("t", title.take(200)).put("u", url))
        for (i in 0 until old.length()) {
            val item = old.optJSONObject(i) ?: continue
            if (item.optString("u") != url && next.length() < 100) next.put(item)
        }
        getSharedPreferences("browser", MODE_PRIVATE).edit().putString(key, next.toString()).apply()
    }

    private fun showList(key: String, title: String) {
        val list = items(key)
        if (list.length() == 0) return toast("$title খালি")
        val shown = minOf(list.length(), 100)
        val names = Array(shown) {
            (list.optJSONObject(it)?.optString("t") ?: "").take(200) }
        if (isFinishing || isDestroyed) return
        try { AlertDialog.Builder(this)
            .setTitle(title)
            .setItems(names) { _, i ->
                val u = list.optJSONObject(i)?.optString("u") ?: ""
                if (u.startsWith("http")) web.loadUrl(u)
            }
            .setNegativeButton("Close", null)
            .show() } catch (e: Exception) { /* finishing race */ }
    }

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_SHORT).show()

    private fun find() {
        val input = EditText(this)
        val dialog = AlertDialog.Builder(this)
            .setTitle("Find in page")
            .setView(input)
            .setPositiveButton("Find / Next", null)
            .setNegativeButton("Close", null)
            .create()
        dialog.setOnDismissListener {
            try { if (::web.isInitialized) web.clearMatches() }
            catch (e: Exception) { } }
        if (isFinishing || isDestroyed) return
        try { dialog.show() } catch (e: Exception) { return }
        var last = ""
        // Set after show() so the dialog stays open between matches.
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            val word = input.text.toString()
            if (word == last) web.findNext(true) else web.findAllAsync(word)
            last = word
        }
    }

    private var desktop = false

    private fun menu(anchor: View) {
        val popup = PopupMenu(this, anchor)
        // Screenshot 47-50 menu order; ✓ shows Block ads / Dark mode /
        // Desktop state. Undercover hides Bookmark-this + History (old).
        val rows = mutableListOf<Pair<String, () -> Unit>>()
        rows.add("New undercover tab" to {
            // Explicit start throws if the built manifest lost
            // BrowserActivity (workflow sed drift).
            try {
                startActivity(Intent(this, BrowserActivity::class.java)
                    .putExtra("url", "https://duckduckgo.com")
                    .putExtra("undercover", true))
            } catch (e: Exception) { toast("নতুন tab খোলা যায়নি") }
        })
        if (!undercover) rows.add("Bookmark this page" to {
            val url = web.url ?: ""
            if (url.startsWith("http")) {
                save("bookmarks", web.title ?: url, url); toast("Bookmark হয়েছে")
            }
        })
        rows.add("Bookmarks" to { showList("bookmarks", "Bookmarks") })
        if (!undercover) rows.add("History" to { showList("history", "History") })
        rows.add("Downloads" to {
            // No downloads app on some phones: crash otherwise
            // (MainActivity's row was guarded, this one was not).
            try {
                startActivity(Intent(DownloadManager.ACTION_VIEW_DOWNLOADS))
            } catch (e: Exception) { toast("Downloads app পাওয়া যায়নি") }
        })
        rows.add("Find in page" to { find() })
        rows.add((if (adsOn) "✓ Block ads" else "Block ads") to {
            adsOn = !adsOn
            getSharedPreferences("browser", MODE_PRIVATE)
                .edit().putBoolean("ads", adsOn).apply()
            getSharedPreferences("onair", MODE_PRIVATE).edit().putString("browserAds", if (adsOn) "1" else "0").apply()
            toast(if (adsOn) "Block ads ON" else "Block ads OFF")
            web.reload()
        })
        rows.add((if (darkOn) "✓ Dark mode" else "Dark mode") to {
            darkOn = !darkOn
            getSharedPreferences("browser", MODE_PRIVATE)
                .edit().putBoolean("dark", darkOn).apply()
            getSharedPreferences("onair", MODE_PRIVATE).edit().putString("browserDark", if (darkOn) "1" else "0").apply()
            if (darkOn) applyDark() else removeDark()
            toast(if (darkOn) "Dark mode ON" else "Dark mode OFF")
        })
        rows.add((if (desktop) "✓ Desktop site" else "Desktop site") to {
            desktop = !desktop
            getSharedPreferences("onair", MODE_PRIVATE).edit().putString("browserDesktop", if (desktop) "1" else "0").apply()
            web.settings.userAgentString =
                if (desktop) "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36"
                else null
            web.settings.useWideViewPort = desktop
            web.settings.loadWithOverviewMode = desktop
            web.reload()
        })
        rows.add("Copy page link" to {
            val clip = getSystemService(Context.CLIPBOARD_SERVICE)
                as? ClipboardManager
            if (clip == null) toast("Copy করা যায়নি") else try {
                clip.setPrimaryClip(ClipData.newPlainText("link",
                    (web.url ?: "").take(8192)))
                toast("Link copy হয়েছে")
            } catch (e: Exception) { toast("Copy করা যায়নি") }
        })
        rows.add("Clear history and cookies" to {
            if (!isFinishing && !isDestroyed) try { AlertDialog.Builder(this)
                    .setTitle("History ও cookies মুছবেন?")
                    .setMessage("অ্যাপের ভেতরের ওয়েবসাইটগুলো থেকে sign out হয়ে যাবেন।")
                    .setNegativeButton("Cancel", null)
                    .setPositiveButton("Clear") { _, _ ->
                        getSharedPreferences("browser", MODE_PRIVATE).edit().remove("history").apply()
                        CookieManager.getInstance().removeAllCookies(null)
                        WebStorage.getInstance().deleteAllData()
                        web.clearHistory()
                        web.clearCache(true)
                    }
                    .show() } catch (e: Exception) { /* finishing race */ }
        })
        rows.forEachIndexed { i, row -> popup.menu.add(0, i, i, row.first) }
        popup.setOnMenuItemClickListener {
            rows.getOrNull(it.itemId)?.second?.invoke()
            true
        }
        // Anchor can detach (rotation/finish) before show: BadToken.
        try { popup.show() } catch (e: Exception) { }
    }

    // Cosmetic half of Block ads: banners/floating boxes served
    // first-party or from rotating hosts never hit the host list,
    // so known ad containers and ad-network iframes are hidden.
    // Narrow selectors only -- players are never matched.
    private fun applyAdCss() {
        if (!::web.isInitialized || isDestroyed) return
        try { web.evaluateJavascript(
            "(function(){try{" +
            "var s=document.getElementById('onair-adcss');" +
            "if(!s){s=document.createElement('style');s.id='onair-adcss';" +
            "document.documentElement.appendChild(s);}" +
            "s.textContent='ins.adsbygoogle,[id^=div-gpt-ad],[id*=google_ads]," +
            "[class*=adsbygoogle],iframe[src*=doubleclick],iframe[src*=googlesyndication]," +
            "iframe[src*=exoclick],iframe[src*=exosrv],iframe[src*=juicyads]," +
            "iframe[src*=trafficjunky],iframe[src*=adsterra],iframe[src*=hilltopads]," +
            "iframe[src*=clickadu],iframe[src*=propellerads],iframe[src*=monetag]," +
            "iframe[src*=popads],iframe[src*=popcash],iframe[src*=magsrv]," +
            "iframe[src*=tsyndicate],[id*=popunder],[class*=popunder]" +
            "{display:none!important;visibility:hidden!important}';" +
            "}catch(e){}})()", null) } catch (e: Exception) { }
    }

    // Dark mode for websites. Old app used androidx.webkit algorithmic
    // darkening; that library is not in this build, so a CSS invert is
    // injected instead — only on pages whose background is light, so an
    // already-dark site is not flipped to light. Images/video are
    // inverted back so they look normal.
    private fun applyDark() {
        if (!::web.isInitialized || isDestroyed) return
        try { web.evaluateJavascript(
            "(function(){try{" +
            "var bg=getComputedStyle(document.body).backgroundColor;" +
            "var m=bg.match(/\\d+/g);var lum=m?(+m[0]*299+ +m[1]*587+ +m[2]*114)/1000:255;" +
            "if(lum<128)return;" +
            "var s=document.getElementById('onair-dark');" +
            "if(!s){s=document.createElement('style');s.id='onair-dark';document.documentElement.appendChild(s);}" +
            "s.textContent='html{filter:invert(1) hue-rotate(180deg);background:#111}" +
            "img,video,canvas,iframe{filter:invert(1) hue-rotate(180deg)}';" +
            "}catch(e){}})()", null) } catch (e: Exception) { }
    }

    private fun removeDark() {
        if (!::web.isInitialized || isDestroyed) return
        try { web.evaluateJavascript(
            "(function(){var s=document.getElementById('onair-dark');" +
            "if(s)s.remove();})()", null) } catch (e: Exception) { }
    }

    // Undercover close: remove cookies + storage of every site opened
    // in it (old ucWipe fallback), then cache/form data. Normal-tab
    // history/bookmarks prefs are never touched here.
    private fun ucWipe() {
        try {
            val cm = CookieManager.getInstance()
            for (h in synchronized(ucHosts) { ArrayList(ucHosts) }) {
                val raw = cm.getCookie("https://$h/") ?: ""
                val names = raw.split(';')
                    .map { it.substringBefore('=').trim() }
                    .filter { it.isNotEmpty() }
                val parts = h.split('.')
                val doms = mutableListOf<String?>(null)
                for (k in 0 until parts.size - 1)
                    doms.add("." + parts.subList(k, parts.size).joinToString("."))
                for (n in names) for (d in doms) {
                    cm.setCookie("https://$h/",
                        "$n=; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/" +
                            (if (d != null) "; Domain=$d" else ""))
                }
                try { WebStorage.getInstance().deleteOrigin("https://$h") } catch (e: Exception) { }
                try { WebStorage.getInstance().deleteOrigin("http://$h") } catch (e: Exception) { }
            }
            cm.flush()
        } catch (e: Exception) { }
        ucHosts.clear()
        try { web.clearCache(true); web.clearFormData(); web.clearHistory() }
        catch (e: Exception) { }
    }

    private fun download(url: String, agent: String, mime: String?, name: String) {
        try {
            val uri = Uri.parse(url)
            if ((uri.scheme != "http" && uri.scheme != "https") ||
                uri.host.isNullOrEmpty()) {
                Toast.makeText(this, "Download করা যায়নি", Toast.LENGTH_SHORT).show()
                return
            }
            // A page-supplied name must not traverse out of Download/.
            val cleaned = name.replace(Regex("[/\\\\\\u0000-\\u001f]"), "_")
                .trim().trim('.').ifEmpty { "download" }
            // A page-supplied name past the filesystem limit made
            // enqueue throw and the download silently never start;
            // truncate the stem, keep the extension.
            val truncated = if (cleaned.length <= 120) cleaned else {
                val dot = cleaned.lastIndexOf('.')
                if (dot > 0 && cleaned.length - dot <= 10)
                    cleaned.substring(0, 120 - (cleaned.length - dot)) +
                        cleaned.substring(dot)
                else cleaned.substring(0, 120)
            }
            // Truncation can split a surrogate pair (emoji name):
            // a lone surrogate is not a valid file name.
            val safeName = if (truncated.isNotEmpty() &&
                truncated.last().isHighSurrogate()) truncated.dropLast(1)
                else truncated
            // DownloadManager owns its notification and has no
            // VISIBILITY_PRIVATE/public-version API, so the title it
            // shows on the lock screen stays generic; the saved file
            // still gets safeName as its destination name below.
            val request = DownloadManager.Request(uri)
                .setMimeType(mime)
                .setTitle("Onair download")
                .setDescription("Downloading...")
                .addRequestHeader("User-Agent",
                    // Empty UA value can make addRequestHeader throw.
                    agent.replace(Regex("[\\r\\n\\u0000-\\u001f\\u007f]"), " ").ifBlank { "Mozilla/5.0" })
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
            // CookieManager scopes cookies to this URL's host. Only
            // attach them over https: DownloadManager may follow a
            // redirect cross-host and cannot be told to strip the
            // header, so a cleartext download gets no cookie at all.
            if (uri.scheme == "https") {
                CookieManager.getInstance().getCookie(url)
                    ?.replace(Regex("[\\r\\n\\u0000-\\u001f\\u007f]"), " ")
                    ?.takeIf { it.isNotBlank() }
                    ?.let { request.addRequestHeader("Cookie", it) }
            }
            // Android 9 and older need a permission for the public folder.
            if (Build.VERSION.SDK_INT >= 29) request.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, safeName)
            else request.setDestinationInExternalFilesDir(this, Environment.DIRECTORY_DOWNLOADS, safeName)
            val dm = getSystemService(Context.DOWNLOAD_SERVICE) as? DownloadManager
                ?: throw IllegalStateException("no DownloadManager")
            dm.enqueue(request)
            Toast.makeText(this, "Download শুরু হয়েছে", Toast.LENGTH_SHORT).show()
        } catch (e: Exception) {
            Toast.makeText(this, "Download করা যায়নি", Toast.LENGTH_SHORT).show()
        }
    }

    private fun toUrl(text: String): String = when {
        text.startsWith("http://") || text.startsWith("https://") -> text
        text.contains('.') && !text.contains(' ') -> "https://$text"
        else -> "https://www.google.com/search?q=" + Uri.encode(text)
    }

    @Suppress("DEPRECATION")
    private fun enterFullScreen() {
        if (!fullSaved) {
            prevOrientation = requestedOrientation
            prevSystemUi = window.decorView.systemUiVisibility
            fullSaved = true
        }
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_FULLSCREEN or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE
    }

    private fun exitFullScreen() {
        if (!fullSaved) return
        fullSaved = false
        requestedOrientation = prevOrientation
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility = prevSystemUi
    }

    private fun leaveFullScreen(restore: Boolean = true) {
        val view = fullView ?: return
        fullView = null
        try { (window.decorView as ViewGroup).removeView(view) }
        catch (e: Exception) { }
        // page is lateinit: an onCreate failure between WebView and
        // page creation must not make destroy crash a second time.
        if (::page.isInitialized) page.visibility = View.VISIBLE
        val cb = fullCallback
        fullCallback = null
        try { cb?.onCustomViewHidden() } catch (e: Exception) { }
        // Back to the embed page: stay landscape/immersive. Back to
        // the normal browser: restore what was there before.
        if (!restore) return
        if (embedFull) enterFullScreen() else exitFullScreen()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // Re-hide the bars after a swipe/dialog stole focus, the same
        // way PlayerActivity re-applies its immersive flags.
        if (hasFocus && (embedFull || fullView != null)) enterFullScreen()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() = handleBack()

    private fun handleBack() {
        when {
            fullView != null -> leaveFullScreen()
            ::web.isInitialized && web.canGoBack() -> web.goBack()
            else -> finish()
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        // Back/forward history + current page for process-death
        // restore. Undercover state is never written anywhere, the
        // system bundle included.
        if (!undercover && ::web.isInitialized) {
            try { web.saveState(outState) } catch (e: Exception) { }
        }
    }

    override fun onPause() {
        // web is lateinit: a failed onCreate (no WebView provider)
        // must not turn pause/resume/destroy into a second crash.
        if (::web.isInitialized) try { web.onPause() } catch (e: Exception) { }
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        if (::web.isInitialized) try { web.onResume() } catch (e: Exception) { }
    }

    override fun onDestroy() {
        // Stop first: a still-loading page could set fresh cookies
        // after the undercover wipe. Detach before destroy (Android
        // warns/crashes destroying an attached WebView on some OEMs).
        if (::web.isInitialized) {
            try { web.stopLoading() } catch (e: Exception) { }
            // HTML5 fullscreen still up: hand the custom view back
            // before destroying the WebView that owns it.
            try { leaveFullScreen(restore = false) } catch (e: Exception) { }
            if (undercover) try { ucWipe() } catch (e: Exception) { }
            try { (web.parent as? ViewGroup)?.removeView(web) }
            catch (e: Exception) { }
            // A throw here skipped super.onDestroy.
            try { web.destroy() } catch (e: Exception) { }
        }
        super.onDestroy()
    }
}

// Well-known ad/tracking servers, exact list from old BrowserOverlay.kt.
// Only used when "Block ads" is on; basic list, not every ad is caught.
private val AD_HOSTS = listOf(
    "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
    "google-analytics.com", "googletagmanager.com", "googletagservices.com", "adnxs.com", "adsrvr.org",
    "taboola.com", "outbrain.com", "criteo.com", "criteo.net", "pubmatic.com", "rubiconproject.com",
    "openx.net", "casalemedia.com", "amazon-adsystem.com", "moatads.com", "scorecardresearch.com",
    "popads.net", "popcash.net", "zoologyfibre.com", "javhd-trk.com", "snaptrckr.fun", "mayzaent.com", "whitetrafsa.com", "myavlive.com", "magsrv.com", "tsyndicate.com", "nomandswitch.cc", "propellerads.com", "onclickads.net", "exoclick.com", "exosrv.com",
    "juicyads.com", "trafficjunky.net", "adsterra.com", "adcash.com", "hilltopads.net", "clickadu.com",
    "mgid.com", "revcontent.com", "yandex.ru", "an.yandex.ru", "adform.net", "smartadserver.com",
    "cdn.pornfhd.com", "ad.gt", "serving-sys.com", "advertising.com", "bidswitch.net", "contextweb.com", "lijit.com",
    "2mdn.net", "zedo.com", "adskeeper.com", "monetag.com", "a-ads.com", "ero-advertising.com",
    "velvetloom.net", "havenclick.com", "defeated.xxx", "jaya9bangla.com", "turbohost65.online", "luugy.com",
    "trafficstars.com", "clickaine.com", "adnium.com", "adspyglass.com", "adtng.com",
    "ad-maven.com", "admaven.com", "clickadu.net", "hilltopads.com", "pushground.com",
    "richpush.com", "pushwhy.com", "datpush.com", "adpushup.com", "adskeeper.co.uk",
    "mgid.net", "dable.io", "content-ad.net", "revcontent.net", "zergnet.com",
    "adblade.com", "engageya.com", "nativendo.com", "plista.com", "ligatus.com"
)

// Social/push hijack targets (old PUSH_HOSTS): a video page
// throwing the tab to Telegram/Facebook/etc. is an ad hop, not
// navigation the user asked for.
private val PUSH_HOSTS = listOf(
    "t.me", "telegram.me", "telegram.org", "telegram.dog", "facebook.com", "fb.com", "fb.me", "fb.watch", "m.me",
    "wa.me", "whatsapp.com", "instagram.com", "tiktok.com", "twitter.com", "x.com", "snapchat.com"
)

private fun isPushHost(h: String): Boolean {
    val host = h.lowercase()
    for (d in PUSH_HOSTS) if (host == d || host.endsWith(".$d")) return true
    return false
}

// Registrable-ish site (m.example.com -> example.com), old siteOf.
private fun siteOf(h: String): String {
    val p = h.lowercase().split('.')
    if (p.size <= 2) return h.lowercase()
    val two = p[p.size - 2]
    return if (p.last().length == 2 &&
        two in listOf("co", "com", "org", "net", "gov", "ac"))
        p.takeLast(3).joinToString(".")
    else p.takeLast(2).joinToString(".")
}

private fun isAdHost(h: String): Boolean {
    val host = h.lowercase()
    for (d in AD_HOSTS) if (host == d || host.endsWith(".$d")) return true
    // Rotating ad domains keep the network name, change the TLD /
    // prefix (exoclick-ads.example, juicyads2.example): match the
    // network label inside any host label, plus plain ad-server
    // subdomains. Subresource + cross-site nav only, so a video
    // CDN file is never touched by this.
    val labels = host.split('.')
    for (label in labels) {
        if (label in listOf("ads", "adserver", "adservice", "popunder",
                "popads", "adsterra", "exoclick", "juicyads",
                "trafficjunky", "hilltopads", "clickadu", "propellerads",
                "monetag", "trafficstars", "clickaine")) return true
        if (label.contains("exoclick") || label.contains("juicyads") ||
            label.contains("trafficjunky") || label.contains("adsterra") ||
            label.contains("hilltopads") || label.contains("popunder"))
            return true
    }
    return false
}
