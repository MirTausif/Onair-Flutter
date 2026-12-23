package com.onair.tv

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.text.Html
import android.util.Log
import android.webkit.CookieManager
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLEncoder
import java.text.Normalizer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Show section: searches the websites the person added, in the background, for one title.
 *
 * - Step A (fast, no browser): every website is first asked directly over the network
 *   (WordPress JSON search + the normal search page). Most websites answer in about a second.
 * - Step B (fallback, same as before): when step A finds nothing, a hidden WebView (max 3 at the same time)
 *   opens the website exactly like before, so JavaScript websites and Cloudflare / captcha pages still work.
 *   Cloudflare / captcha pages are reported as "verify" so the app can ask the person to pass them.
 * - The person never sees any of this.
 * - Results go back to the page as JSON through [deliver] (window.__nat.sres).
 *
 * Must be created and called on the UI thread.
 */
class SiteSearcher(
    private val ctx: Context,
    private val ua: String,
    private val deliver: (String) -> Unit
) {
    private class Site(val id: String, val name: String, val url: String)
    private class Req(
        val run: Int,
        val queries: List<String>,
        val terms: List<String>,
        val year: String,
        val sites: List<Site>,
        val kind: String,       // tv / movie / anime / adult
        val seasons: Int,
        val eps: Int,
        val code: String,       // the person's own search when it looks like a code (SORA-552), else ""
        val shorts: List<String>, // shorter versions of a long title (weaker matches)
        val season: Int = 0,     // the season the person chose (0 = none)
        val year2: String = "",   // the show's first year (a website may use it for a later season)
        val tid: String = ""     // TMDB id (movies only): some websites open straight from it
    )

    private class Hit(val title: String, val url: String, val score: Int, val best: Boolean = false)

    private val ui = Handler(Looper.getMainLooper())
    private val prefs = ctx.getSharedPreferences("onair_site_search", Context.MODE_PRIVATE)
    private var req: Req? = null
    private val queue = ArrayList<Site>()
    private val active = ArrayList<Job>()
    private val stopped = HashSet<String>()      // websites the person stopped for this title

    // hidden browsers: only a few at the same time (they are heavy), the others wait here
    private var webActive = 0
    private val webWait = ArrayList<Job>()

    // network workers for the fast step (no browser needed)
    private val pool: ThreadPoolExecutor by lazy {
        ThreadPoolExecutor(16, 16, 20L, TimeUnit.SECONDS, LinkedBlockingQueue<Runnable>()).apply {
            allowCoreThreadTimeOut(true)
        }
    }

    // ------------------------------------------------------------------ public API

    /** search order: MovieLinkBD, Seriale, Koddo, Nightflix, Cinejoy first, then the rest (fastest first) */
    private fun prioRank(url: String): Int {
        val h = url.lowercase()
        val i = listOf("movielinkbd", "seriale", "koddo", "nightflix", "cinejoy").indexOfFirst { h.contains(it) }
        return if (i < 0) 5 else i
    }

    fun start(json: String) {
        cancel()
        val o = try { JSONObject(json) } catch (_: Throwable) { return }
        val sites = ArrayList<Site>()
        val sa = o.optJSONArray("sites") ?: JSONArray()
        for (i in 0 until sa.length()) {
            val s = sa.optJSONObject(i) ?: continue
            val u = s.optString("url")
            if (!(u.startsWith("http://") || u.startsWith("https://"))) continue
            sites.add(Site(s.optString("id"), s.optString("name"), u))
        }
        val title = o.optString("title").trim()
        if (title.isEmpty() || sites.isEmpty()) return
        // what the person typed in the Show search box (searched first)
        // JAV: the code of the card the person opened (title, else another name of it) is the main search word,
        // never the (maybe partial) text typed in the search box ("MISM" / "MISM-12" -> card "MISM-127")
        val aaAll = o.optJSONArray("alts")
        var cardCode = ""
        if (o.optString("type") == "adult") {
            cardCode = codeIn(o.optString("title"))
            if (cardCode.isEmpty() && aaAll != null) {
                for (i in 0 until aaAll.length()) { cardCode = codeIn(aaAll.optString(i)); if (cardCode.isNotEmpty()) break }
            }
        }
        val typed = if (cardCode.isNotEmpty()) "" else o.optString("uq").trim()
        val typedTokens = norm(typed).split(' ').filter { it.isNotEmpty() }
        val isCode = parseCode(typed) != null
        // the text typed in the Show search box is used only for an adult code; a movie / series card is searched by its own name
        val typedUseful = o.optString("type") == "adult" && typed.isNotEmpty() && norm(typed) != norm(title) && (isCode || typedTokens.size >= 2)

        // names that count as a match: the title and up to four other names (English, romaji, synonyms)
        val queries = ArrayList<String>()
        if (typedUseful) queries.add(typed)
        if (queries.none { norm(it) == norm(title) }) queries.add(title)
        val aa = o.optJSONArray("alts")
        if (aa != null) {
            for (i in 0 until aa.length()) {
                val a = aa.optString(i).trim()
                if (a.isNotEmpty() && queries.none { norm(it) == norm(a) } && queries.size < 5) queries.add(a)
            }
        }
        // search words (max 5): the names, then without apostrophes (Don't -> Dont), then without season / subtitle
        val terms = ArrayList<String>()
        fun addTerm(x: String) {
            val v = x.trim()
            if (v.length >= 2 && terms.none { norm(it) == norm(v) } && terms.size < 5) terms.add(v)
        }
        if (typedUseful) addTerm(typed)
        addTerm(title)
        // other names (English, romanized...) are searched right after the title; a code / adult card keeps its own words
        if (o.optString("type") != "adult" && aa != null) {
            var n = 0
            for (i in 0 until aa.length()) { if (n >= 2) break; val x = aa.optString(i).trim(); if (x.length >= 2 && terms.none { norm(it) == norm(x) }) { addTerm(x); n++ } }
        }
        val shorts = shortVariants(title)
        for (sv in shorts) addTerm(sv)
        addTerm(title.replace(Regex("['\u2019`]"), ""))
        addTerm(simplify(title))
        for (q in queries) addTerm(q)
        // JAV-style title that starts with a code ("BDST-131 - Long title ..."): search the websites with the code only
        var titleCode = cardCode
        if (titleCode.isNotEmpty()) {
            terms.clear()
            terms.addAll(codeVariants(titleCode))
            if (queries.none { norm(it) == norm(titleCode) }) queries.add(0, titleCode)
        } else if (isCode) {
            // a code typed by the person: SORA-552 / SORA552 / SORA 552 are all tried (websites search them differently)
            val merged = ArrayList<String>()
            for (v in codeVariants(typed) + terms) if (merged.none { it.equals(v, true) } && merged.size < 4) merged.add(v)
            terms.clear()
            terms.addAll(merged)
        }
        // websites that answered fastest last time start first
        // (a website that gave real results before gets a bonus; one that never does goes later)
        try { sites.sortBy { prioRank(it.url) * 100_000L + prefs.getLong("ms:" + originOf(it.url), 2500L) - prefs.getInt("sc:" + originOf(it.url), 0) * 400L } } catch (_: Throwable) {}
        val r = Req(
            o.optInt("run"), queries, terms, o.optString("year").trim(), sites,
            o.optString("type"), o.optInt("seasons"), o.optInt("eps"),
            if (titleCode.isNotEmpty()) titleCode else if (isCode) typed else "",
            if (titleCode.isNotEmpty() || isCode) emptyList() else shorts,
            o.optInt("season"), o.optString("year2").trim(), o.optString("tid").trim()
        )
        req = r
        for (s in sites) {
            queue.add(s)
            emit(r.run, s, "wait", null, s.url)
        }
        pump()
    }

    /** The person stopped the search on one website (wrong website): its work ends and the next one may start. */
    fun skip(id: String) {
        val r = req ?: return
        val s = r.sites.firstOrNull { it.id == id } ?: return
        val q = queue.indexOfFirst { it.id == id }
        if (q >= 0) queue.removeAt(q)
        val j = active.firstOrNull { it.s.id == id }
        if (j != null) {
            j.kill()
            active.remove(j)
        }
        if (q < 0 && j == null) return          // it already finished: nothing to stop
        stopped.add(id)
        emit(r.run, s, "stopped", null, s.url)
        pump()
    }

    /** The person turned the search on again for a website that was stopped. */
    fun resume(id: String) {
        val r = req ?: return
        if (!stopped.remove(id)) return
        val s = r.sites.firstOrNull { it.id == id } ?: return
        queue.add(0, s)
        emit(r.run, s, "wait", null, s.url)
        pump()
    }

    /** The person passed a website's verification and came back: only that website searches again, the other results stay. */
    fun rerun(id: String) {
        val r = req ?: return
        val s = r.sites.firstOrNull { it.id == id } ?: return
        if (queue.any { it.id == id } || active.any { it.s.id == id }) return   // already working
        stopped.remove(id)
        queue.add(0, s)
        emit(r.run, s, "wait", null, s.url)
        pump()
    }

    fun cancel() {
        req = null
        stopped.clear()
        queue.clear()
        webWait.clear()
        harvestQueue.clear()
        for (j in ArrayList(active)) j.kill()
        active.clear()
        webActive = 0
    }

    // ------------------------------------------------------------------ queue

    private fun pump() {
        val r = req ?: return
        while (active.size < MAX_PARALLEL && queue.isNotEmpty()) {
            val s = queue.removeAt(0)
            val direct = directUrl(r, s)
            if (direct != null) {
                emit(r.run, s, "found", listOf(Hit(r.queries.firstOrNull() ?: "", direct, 100, true)), direct, "direct link (TMDB id)")
                ui.post { harvest(r.run, s, direct) }
                continue
            }
            val j = Job(r, s)
            active.add(j)
            j.begin()
        }
    }

    /** Websites that open a movie straight from its TMDB id: no search needed. */
    private fun directUrl(r: Req, s: Site): String? {
        if (!Regex("\\d{3,9}").matches(r.tid)) return null
        val host = (Uri.parse(s.url).host ?: "").removePrefix("www.").lowercase()
        // Nightflix opens straight from the TMDB id for a movie and for a series (its search cards are not links)
        if (host == "nightflix.st" && (r.kind == "movie" || r.kind == "tv")) return "https://nightflix.st/watch/" + r.kind + "/" + r.tid
        if (r.kind != "movie") return null
        return when (host) {
            "67movies.st" -> "https://67movies.st/watch/movie/" + r.tid
            "hydrahd.org" -> "https://yuppow.app/movies/" + r.tid + "/"   // HydraHD only shows the yuppow.app page inside a frame
            else -> null
        }
    }

    /** A hidden browser slot became free: the next waiting website may open its browser. */
    private fun pumpWeb() {
        while (webActive < MAX_WEB && webWait.isNotEmpty()) {
            val j = webWait.removeAt(0)
            if (j.isAlive()) j.openWeb()
        }
    }

    /** Some websites keep the video on a second page: open it straight (123moviehouse: movie page -> player.html). */
    private fun fixUrl(u: String): String {
        try {
            if (u.contains("?") || u.contains("#")) return u
            val p = Uri.parse(u)
            val host = (p.host ?: "").removePrefix("www.").lowercase()
            if (host == "123moviehouse.online" && Regex("^/movie/[^/]+-\\d+/?$").matches(p.path ?: "")) return u.trimEnd('/') + "/player.html"
            if (host == "cinejoy.zip" && Regex("^/movie/\\d+/[^/]+/?$").matches(p.path ?: "")) return u.trimEnd('/') + "/watch"   // Cinejoy: the server list is on the /watch page
        } catch (_: Throwable) {}
        return u
    }

    private fun emit(run: Int, s: Site, status: String, hits: List<Hit>?, link: String, dbg: String = "") {
        try {
            val o = JSONObject()
            o.put("run", run)
            o.put("site", s.id)
            o.put("status", status)
            o.put("link", link)
            o.put("dbg", dbg)
            val a = JSONArray()
            if (hits != null) {
                for (h in hits) a.put(JSONObject().put("t", h.title).put("u", fixUrl(h.url)).put("s", h.score).put("b", h.best))
            }
            o.put("items", a)
            // these two characters are legal in JSON but break a JavaScript string
            val js = o.toString().replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")
            deliver(js)
        } catch (t: Throwable) {
            Log.e("NoirTV", "site search emit failed", t)
        }
    }

    // ------------------------------------------------------------------ background server harvest
    // After a website has the title, its page is opened once more in a hidden browser and every other server / player
    // address on it (data-provider-url, data-embed, iframe ...) is sent to the app as extra sources of that website.

    private val harvestQueue = ArrayList<Triple<Int, Site, String>>()
    private var harvestActive = 0
    private val harvested = HashSet<String>()

    private fun harvest(run: Int, s: Site, url: String) {
        if (req?.run != run) return
        if (!(url.startsWith("http://") || url.startsWith("https://"))) return
        if (!harvested.add(run.toString() + "|" + s.id)) return
        harvestQueue.add(Triple(run, s, fixUrl(url)))
        harvestPump()
    }

    private fun harvestPump() {
        while (harvestActive < 2 && harvestQueue.isNotEmpty()) {
            val t = harvestQueue.removeAt(0)
            if (req?.run != t.first) continue
            harvestActive++
            harvestOne(t.first, t.second, t.third)
        }
    }

    private fun harvestOne(run: Int, s: Site, url: String) {
        var v: WebView? = null
        var done = false
        var scheduled = false
        var p1 = JSONArray()
        fun end(items: JSONArray?) {
            if (done) return
            done = true
            try { v?.stopLoading(); v?.destroy() } catch (_: Throwable) {}
            v = null
            harvestActive--
            if (items != null && items.length() > 0 && req?.run == run) emitSrv(run, s, items)
            harvestPump()
        }
        try {
            val w = WebView(ctx)
            v = w
            try { w.layout(0, 0, 1080, 1920) } catch (_: Throwable) {}
            w.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                userAgentString = ua
                blockNetworkImage = true
                mediaPlaybackRequiresUserGesture = true
                javaScriptCanOpenWindowsAutomatically = false
                setSupportMultipleWindows(false)
                allowFileAccess = false
                allowContentAccess = false
            }
            // waits (max ~14 s) until the drop-down step has pressed every server, then sends: drop-down servers first, then the rest
            fun pollDd(n: Int) {
                if (done) return
                try {
                    w.evaluateJavascript("JSON.stringify({d:window.__hvd||0,a:window.__hv2||[]})") { raw2 ->
                        try {
                            val s2 = JSONTokener(raw2 ?: "null").nextValue() as? String
                            val o2 = if (s2 != null) JSONObject(s2) else null
                            val fin = o2 == null || o2.optInt("d") == 1
                            if (!fin && n < 50) {
                                ui.postDelayed({ pollDd(n + 1) }, 700L)
                            } else {
                                val all = JSONArray()
                                val a2 = o2?.optJSONArray("a")
                                if (a2 != null) for (i in 0 until a2.length()) all.put(a2.get(i))
                                for (i in 0 until p1.length()) all.put(p1.get(i))
                                end(all)
                            }
                        } catch (_: Throwable) { end(p1) }
                    }
                } catch (_: Throwable) { end(p1) }
            }
            w.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                    val sc = request.url.scheme ?: ""
                    return !(sc == "http" || sc == "https")
                }

                override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                    val p = (request.url.path ?: "").lowercase()
                    var block = BLOCKED_EXT.any { p.endsWith(it) }
                    if (!block && !request.isForMainFrame) {
                        val host = (request.url.host ?: "").lowercase()
                        block = AD_HOSTS.any { host.contains(it) }
                    }
                    if (block) return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
                    return null
                }

                override fun onPageFinished(view: WebView, u: String?) {
                    if (scheduled || done) return
                    scheduled = true
                    ui.postDelayed({
                        if (done) return@postDelayed
                        try {
                            w.evaluateJavascript(HARVEST_JS) { raw ->
                                try {
                                    val str = JSONTokener(raw ?: "null").nextValue() as? String
                                    p1 = if (str != null) JSONArray(str) else JSONArray()
                                    // step 2: a server drop-down (67movies): press every server one by one and read its player address
                                    w.evaluateJavascript(HARVEST_DD_JS) { _ -> }
                                    ui.postDelayed({ pollDd(0) }, 900L)
                                } catch (_: Throwable) { end(null) }
                            }
                        } catch (_: Throwable) { end(null) }
                    }, 3500L)
                }

                override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                    if (request.isForMainFrame) ui.post { end(null) }
                }
            }
            w.loadUrl(url)
            ui.postDelayed({ end(null) }, 60_000L)
        } catch (t: Throwable) {
            Log.e("NoirTV", "server harvest failed", t)
            end(null)
        }
    }

    private fun emitSrv(run: Int, s: Site, items: JSONArray) {
        try {
            val o = JSONObject()
            o.put("run", run)
            o.put("site", s.id)
            o.put("status", "srv")
            o.put("link", s.url)
            o.put("dbg", "")
            o.put("items", items)
            deliver(o.toString().replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))
        } catch (t: Throwable) {
            Log.e("NoirTV", "server list emit failed", t)
        }
    }

    // ------------------------------------------------------------------ fast network step (no browser)

    private fun httpGet(url0: String): String? {
        var url = url0
        for (hop in 0 until 5) {
            val c = URL(url).openConnection() as HttpURLConnection
            try {
                c.instanceFollowRedirects = false
                c.connectTimeout = 4_000
                c.readTimeout = 6_000
                c.setRequestProperty("User-Agent", ua)
                c.setRequestProperty("Accept", "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.5")
                c.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                try {
                    val ck = CookieManager.getInstance().getCookie(url)
                    if (!ck.isNullOrEmpty()) c.setRequestProperty("Cookie", ck)
                } catch (_: Throwable) {}
                val code = c.responseCode
                if (code in 301..308 && code != 304) {
                    val loc = c.getHeaderField("Location") ?: return null
                    url = URI(url).resolve(loc).toString()
                    if (!(url.startsWith("http://") || url.startsWith("https://"))) return null
                    continue
                }
                if (code != 200) return null
                val ct = c.contentType ?: ""
                val cs = Regex("(?i)charset=([\\w-]+)").find(ct)?.groupValues?.get(1) ?: "UTF-8"
                val out = ByteArrayOutputStream()
                c.inputStream.use { ins ->
                    val buf = ByteArray(16 * 1024)
                    while (out.size() < MAX_BODY) {
                        val n = ins.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                    }
                }
                val body = try { String(out.toByteArray(), charset(cs)) } catch (_: Throwable) { String(out.toByteArray(), Charsets.UTF_8) }
                if (CHALLENGE_BODY.containsMatchIn(body.take(6000))) return null
                return body
            } finally {
                try { c.disconnect() } catch (_: Throwable) {}
            }
        }
        return null
    }

    /** WordPress built-in search: tiny JSON answer. Returns links in the same shape as the page scan. */
    private fun fetchWp(origin: String, term: String): JSONArray {
        val out = JSONArray()
        val body = httpGet(origin + "/wp-json/wp/v2/search?per_page=12&_fields=title,url&search=" + URLEncoder.encode(term, "UTF-8"))
            ?: return out
        val arr = try { JSONArray(body.trim()) } catch (_: Throwable) { return out }
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val u = o.optString("url")
            if (!(u.startsWith("http://") || u.startsWith("https://"))) continue
            val tObj = o.optJSONObject("title")
            val t = clean(tObj?.optString("rendered") ?: o.optString("title"))
            out.put(JSONObject().put("h", u).put("t", t).put("a", ""))
        }
        return out
    }

    /** True when the page is not readable without JavaScript (cannot judge) or when it really mentions the title. */
    private fun pageHasTitle(url: String, r: Req): Boolean {
        val body = httpGet(url) ?: return true
        val plain = TAGS.replace(DROP_SCRIPT.replace(body, " "), " ")
        if (plain.length < 800) return true
        val text = clean(plain.take(80_000))
        return r.queries.any { hasPhrase(it, text) } || r.shorts.any { hasPhrase(it, text) }
    }

    /** A website's own JSON search address. Returns null when it did not answer with readable JSON. */
    private fun fetchApi(tpl: String, term: String, origin: String): JSONArray? {
        val body = httpGet(tpl.replace("__Q__", URLEncoder.encode(term, "UTF-8"))) ?: return null
        val t = body.trim()
        val root: Any = try {
            if (t.startsWith("[")) JSONArray(t) else if (t.startsWith("{")) JSONObject(t) else return null
        } catch (_: Throwable) { return null }
        val out = JSONArray()
        jsonLinks(root, origin, out, 0)
        return out
    }

    /** Walks any JSON answer and collects every object that has a title and a page address. */
    private fun jsonLinks(node: Any?, origin: String, out: JSONArray, depth: Int) {
        if (depth > 7 || out.length() >= 120) return
        if (node is JSONArray) {
            for (i in 0 until minOf(node.length(), 120)) jsonLinks(node.opt(i), origin, out, depth + 1)
        } else if (node is JSONObject) {
            var title = ""
            for (k in JSON_TITLE) {
                val v = node.opt(k)
                val x = if (v is JSONObject) v.optString("rendered") else if (v is String) v else ""
                if (x.isNotBlank()) { title = clean(x); break }
            }
            var link = ""
            for (k in JSON_URL) {
                val v = node.optString(k)
                if (v.startsWith("http://") || v.startsWith("https://")) { link = v; break }
                if (v.startsWith("/") && !v.startsWith("//") && v.length > 1) { link = origin + v; break }
            }
            if (title.isNotEmpty() && link.isNotEmpty()) out.put(JSONObject().put("h", link).put("t", title).put("a", ""))
            val it = node.keys()
            while (it.hasNext()) {
                val v = node.opt(it.next())
                if (v is JSONArray || v is JSONObject) jsonLinks(v, origin, out, depth + 1)
            }
        }
    }

    private fun fetchHtml(url: String): JSONArray {
        val body = httpGet(url) ?: return JSONArray()
        return parseLinks(body, url)
    }

    private fun clean(x: String): String {
        if (x.isEmpty()) return ""
        val s = try { Html.fromHtml(x, Html.FROM_HTML_MODE_LEGACY).toString() } catch (_: Throwable) { x }
        return s.replace('\uFFFC', ' ').replace('\u00A0', ' ').replace(WS, " ").trim()
    }

    /** Reads the links of a result page (menus, sidebars and footers are skipped) - same output as the page scan. */
    private fun parseLinks(html: String, base: String): JSONArray {
        val out = JSONArray()
        val h = DROP_BLOCKS.replace(html, " ")
        var count = 0
        for (m in ANCHOR.findAll(h)) {
            if (count >= 400) break
            val attrs = m.groupValues[1]
            val inner = m.groupValues[2]
            val hm = HREF.find(attrs) ?: continue
            val raw = Html.fromHtml(hm.groupValues[2].ifEmpty { hm.groupValues[3] }, Html.FROM_HTML_MODE_LEGACY).toString().trim()
            if (raw.isEmpty() || raw.startsWith("#") || raw.startsWith("javascript:", true) || raw.startsWith("mailto:", true)) continue
            val parsed: Pair<String, String> = try {
                val u = URI(base).resolve(raw.replace(" ", "%20"))
                val sc = u.scheme ?: ""
                if (sc != "http" && sc != "https") null
                else Pair(u.toString().substringBefore('#'), u.path ?: "")
            } catch (_: Throwable) {
                null
            } ?: continue
            val abs = parsed.first
            val path = parsed.second
            if (path == "/" || path.isEmpty() || BAD_PATH.containsMatchIn(path) || abs == base) continue
            val hd = HEADING.find(inner)?.groupValues?.get(2)
            val ta = TITLE_ATTR.find(attrs)?.groupValues?.get(1)
            var tx = clean(hd ?: ta ?: inner)
            if (tx.length < 2 || tx.length > 220) {
                val alt = clean(IMG_ALT.find(inner)?.groupValues?.get(1) ?: "")
                tx = if (alt.length in 2..220) alt else ""
            }
            if (GENERIC_ALT.containsMatchIn(tx)) tx = ""
            out.put(JSONObject().put("h", abs).put("t", tx).put("a", ""))
            count++
        }
        return out
    }

    // ------------------------------------------------------------------ one website

    @SuppressLint("SetJavaScriptEnabled")
    private inner class Job(val r: Req, val s: Site) {
        var w: WebView? = null
        @Volatile var dead = false
        var phase = 0           // 0 = find the search form on the home page, 1 = read the result page
        var qi = 0               // which search word is being used
        var tpl = ""             // search address with __Q__ where the title goes
        var firstTpl = ""        // the first search address used for this website
        var altTries = 0         // how many other search addresses were tried
        var fromCache = false
        var formFound = false
        var pageStart = 0L
        var lastCount = -1
        var stable = 0
        var lastChallenge = false
        var curUrl = s.url
        var lastUrl = ""        // address of the page that answered the last check
        var staleUrl = ""       // the page that was showing before the newest load started
        val born0 = System.currentTimeMillis()
        var born = born0        // when the hidden browser started
        var hasWeb = false      // this website holds a hidden browser slot
        private val tick = Runnable { poll() }

        // fast network step
        @Volatile var fastActive = false
        var fastTried = false
        var fastRes: Array<Array<JSONArray?>> = emptyArray()
        var htmlTpl = ""
        var htmlCached = false
        var apiTpl: String? = null                 // learned JSON search address of this website (or null)
        @Volatile var apiCand = ""                 // JSON address seen while the hidden browser searched
        @Volatile var apiSaved = false
        private val apiOk = AtomicInteger(0)       // how many API answers were readable JSON
        private val fastTimeout = Runnable { if (fastActive && isAlive()) evaluateFast(true) }

        private fun alive() = !dead && req === r
        fun isAlive() = alive()

        /** The search address of a website that is on the known list (or null). */
        private fun knownTpl(): String? {
            val o = originOf(s.url)
            val h = try { java.net.URI(o).host ?: "" } catch (_: Throwable) { "" }
            for ((k, v) in KNOWN_TPL) if (h == k || h.endsWith(".$k")) return o + v
            return null
        }

        private val altList: List<String> by lazy {
            val o = originOf(s.url)
            listOf(
                "$o/search?query=__Q__", "$o/?s=__Q__", "$o/search?q=__Q__", "$o/search?ft=0&vt=__Q__", "$o/search?vt=__Q__", "$o/search/__Q__", "$o/?q=__Q__",
                "$o/search?keyword=__Q__", "$o/search.php?q=__Q__",
                "$o/?search=__Q__", "$o/search?s=__Q__", "$o/search/?q=__Q__",
                "$o/search?search=__Q__", "$o/search?term=__Q__", "$o/search?title=__Q__",
                "$o/search?keywords=__Q__", "$o/?query=__Q__"
            )
                .filter { it != firstTpl }
                .take(ALT_MAX + ECHO_MAX)
        }

        var echoSkips = 0       // search addresses dropped quickly because the site showed an EMPTY search ("0 results for \"\"")

        /** Opens the next other search address. [echo] = the site did not understand the last one (it showed an empty search). */
        private fun nextAlt(echo: Boolean): Boolean {
            if (altTries >= altList.size) return false
            if (!echo && altTries - echoSkips >= ALT_MAX) return false
            if (echo) echoSkips++
            val pick = altList[altTries]
            altTries++
            if (fromCache) prefs.edit().remove("tpl2:" + originOf(s.url)).apply()
            tpl = pick
            fromCache = false
            formFound = false
            qi = 0
            load(searchUrl())
            next()
            return true
        }

        fun begin() {
            emit(r.run, s, "search", null, s.url)
            val ts = prefs.getLong("wv:" + originOf(s.url), 0L)
            val needBrowser = ts > 0 && System.currentTimeMillis() - ts < WV_FLAG_MS
            if (needBrowser) startWeb() else beginFast()
        }

        // ---- fast step

        private fun htmlUrl(i: Int): String = htmlTpl.replace("__Q__", URLEncoder.encode(r.terms[i], "UTF-8"))

        private fun beginFast() {
            fastActive = true
            fastTried = true
            val o = originOf(s.url)
            val cached = prefs.getString("tpl2:$o", null)
            htmlCached = cached != null && cached.contains("__Q__")
            htmlTpl = knownTpl() ?: (if (htmlCached) cached!! else "$o/?s=__Q__")
            val n = r.terms.size
            val api = prefs.getString("api:$o", null)?.takeIf { it.contains("__Q__") }
            apiTpl = api
            fastRes = Array(n) { arrayOfNulls<JSONArray>(3) }
            if (api == null) for (ti in 0 until n) fastRes[ti][2] = JSONArray()   // no API known: nothing to wait for
            for (ti in 0 until n) {
                for (st in 0..2) {
                    if (st == 2 && api == null) continue
                    pool.execute {
                        if (dead || !fastActive) return@execute
                        val links = try {
                            when (st) {
                                0 -> fetchWp(o, r.terms[ti])
                                1 -> fetchHtml(htmlUrl(ti))
                                else -> fetchApi(api!!, r.terms[ti], o)?.also { apiOk.incrementAndGet() } ?: JSONArray()
                            }
                        } catch (_: Throwable) {
                            JSONArray()
                        }
                        ui.post { onFast(ti, st, links) }
                    }
                }
            }
            ui.postDelayed(fastTimeout, FAST_MS)
        }

        private fun onFast(ti: Int, st: Int, links: JSONArray) {
            if (!fastActive || !isAlive()) return
            fastRes[ti][st] = links
            evaluateFast(false)
        }

        private fun evaluateFast(force: Boolean) {
            if (!fastActive || !isAlive()) return
            for (ti in fastRes.indices) {
                val a = fastRes[ti]
                if (!force && a.any { it == null }) return   // the earlier search word is still running
                val merged = JSONArray()
                for (x in a) if (x != null) for (k in 0 until x.length()) merged.put(x.opt(k))
                val pageU = htmlUrl(ti)
                val hits = rank(merged, r, pageU)
                if (hits.isNotEmpty()) {
                    fastActive = false
                    ui.removeCallbacks(fastTimeout)
                    val h = a[1]
                    if (!htmlCached && h != null && rank(h, r, pageU).isNotEmpty()) {
                        prefs.edit().putString("tpl2:" + originOf(s.url), htmlTpl).apply()
                    }
                    finish("found", hits, pageU)
                    return
                }
            }
            // nothing found without a browser: continue with the hidden browser exactly like before
            fastActive = false
            ui.removeCallbacks(fastTimeout)
            // the learned API answered nothing readable at all: it is out of date, forget it
            if (apiTpl != null && apiOk.get() == 0 && !force) prefs.edit().remove("api:" + originOf(s.url)).apply()
            startWeb()
        }

        // ---- hidden browser step

        fun startWeb() {
            if (!alive()) return
            if (webActive >= MAX_WEB) {
                if (!webWait.contains(this)) webWait.add(this)
                return
            }
            openWeb()
        }

        fun openWeb() {
            if (!alive() || hasWeb) return
            webActive++
            hasWeb = true
            born = System.currentTimeMillis()
            try {
                val v = WebView(ctx)
                w = v
                try { v.layout(0, 0, 1080, 1920) } catch (_: Throwable) {}
                v.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    userAgentString = ua
                    blockNetworkImage = true
                    mediaPlaybackRequiresUserGesture = true
                    javaScriptCanOpenWindowsAutomatically = false
                    setSupportMultipleWindows(false)
                    allowFileAccess = false
                    allowContentAccess = false
                }
                try { CookieManager.getInstance().setAcceptThirdPartyCookies(v, true) } catch (_: Throwable) {}
                v.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                        val sc = request.url.scheme ?: ""
                        return !(sc == "http" || sc == "https")
                    }

                    // no videos, music, fonts, ads or trackers: this is only a text search
                    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                        noteApi(request)
                        val p = (request.url.path ?: "").lowercase()
                        var block = BLOCKED_EXT.any { p.endsWith(it) }
                        if (!block && !request.isForMainFrame) {
                            val host = (request.url.host ?: "").lowercase()
                            block = AD_HOSTS.any { host.contains(it) }
                        }
                        if (block) {
                            return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
                        }
                        return null
                    }

                    override fun onPageFinished(view: WebView, url: String?) {
                        // check the page right when it finishes instead of waiting for the next timer tick
                        if (alive()) {
                            ui.removeCallbacks(tick)
                            ui.post(tick)
                        }
                    }

                    override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                        if (request.isForMainFrame && alive()) {
                            ui.post { finish("error", emptyList(), curUrl) }
                        }
                    }
                }
                val cached = prefs.getString("tpl2:" + originOf(s.url), null)
                if (cached != null && cached.contains("__Q__")) {
                    tpl = cached
                    firstTpl = cached
                    fromCache = true
                    phase = 1
                    load(searchUrl())
                } else {
                    phase = 0
                    load(s.url)
                }
                ui.postDelayed(tick, POLL_MS)
            } catch (t: Throwable) {
                Log.e("NoirTV", "site search start failed", t)
                finish("error", emptyList(), s.url)
            }
        }

        /** The page itself asks a JSON address with the title in it: remember it (checked before it is saved). */
        private fun noteApi(request: WebResourceRequest) {
            try {
                if (apiCand.isNotEmpty() || request.isForMainFrame || request.method != "GET" || phase != 1) return
                val h = request.requestHeaders
                if (h != null && h.keys.any { it.equals("Authorization", true) || it.contains("api-key", true) || it.contains("token", true) }) return
                val host = (request.url.host ?: "").lowercase()
                if (AD_HOSTS.any { host.contains(it) }) return
                val path = (request.url.path ?: "").lowercase()
                if (STATIC_EXT.any { path.endsWith(it) }) return
                val base = (Uri.parse(s.url).host ?: "").lowercase().removePrefix("www.").split('.').let { if (it.size >= 2) it[it.size - 2] else it[0] }
                if (base.length < 3 || !host.contains(base)) return
                val term = r.terms.getOrNull(qi) ?: return
                val full = request.url.toString()
                val enc = URLEncoder.encode(term, "UTF-8")
                val t = when {
                    full.contains(enc) -> full.replace(enc, "__Q__")
                    full.contains(enc.replace("+", "%20")) -> full.replace(enc.replace("+", "%20"), "__Q__")
                    else -> ""
                }
                if (t.contains("__Q__")) apiCand = t
            } catch (_: Throwable) {}
        }

        /** A learned JSON address is only saved after it really returned this website's results. */
        private fun verifyApi() {
            val cand = apiCand
            if (cand.isEmpty() || apiSaved) return
            apiSaved = true
            val o = originOf(s.url)
            val term = r.terms.getOrNull(qi) ?: return
            pool.execute {
                try {
                    val links = fetchApi(cand, term, o) ?: return@execute
                    if (rank(links, r, "").isNotEmpty()) prefs.edit().putString("api:$o", cand).apply()
                } catch (_: Throwable) {}
            }
        }

        private fun load(url: String) {
            curUrl = url
            staleUrl = lastUrl
            pageStart = System.currentTimeMillis()
            lastCount = -1
            stable = 0
            try { w?.loadUrl(url) } catch (_: Throwable) {}
        }

        private fun searchUrl(): String =
            tpl.replace("__Q__", URLEncoder.encode(r.terms[qi], "UTF-8"))

        private fun next() {
            if (alive()) {
                ui.removeCallbacks(tick)          // never more than one timer at a time
                ui.postDelayed(tick, POLL_MS)
            }
        }

        private fun poll() {
            if (!alive()) return
            val now = System.currentTimeMillis()
            if (now - born > TOTAL_MS) {
                val loaded = lastUrl.isNotEmpty() && !lastUrl.startsWith("about:")
                finish(if (lastChallenge) "verify" else if (loaded) "none" else "error", emptyList(), curUrl, "timeout | phase=" + phase + " | links=" + lastCount + " | " + lastUrl.take(100))
                return
            }
            val v = w ?: return
            try {
                v.evaluateJavascript(if (phase == 0) FORM_JS else SCAN_JS) { raw: String? -> onProbe(raw ?: "") }
            } catch (_: Throwable) {
                next()
            }
        }

        private fun onProbe(raw: String) {
            if (!alive()) return
            val txt = try { JSONArray("[$raw]").optString(0) } catch (_: Throwable) { "" }
            val o = try { JSONObject(txt) } catch (_: Throwable) { null }
            if (o == null) { next(); return }
            val now = System.currentTimeMillis()

            // the blank start page, or the old page while the new one is still loading, must not be read
            lastUrl = o.optString("u")
            if (lastUrl.isEmpty() || lastUrl.startsWith("about:")) { next(); return }
            if (staleUrl.isNotEmpty() && lastUrl == staleUrl && now - pageStart < PAGE_MS) { next(); return }

            lastChallenge = o.optBoolean("ch")
            if (lastChallenge) {
                // a "checking your browser" page often passes by itself in a few seconds
                if (now - pageStart > CHALLENGE_MS) finish("verify", emptyList(), curUrl) else next()
                return
            }
            val done = o.optBoolean("done")

            if (phase == 0) {
                if (!o.optBoolean("form") && (now - pageStart < 3_500L || (!done && now - pageStart < PAGE_MS))) { next(); return }
                var t = o.optString("tpl")
                formFound = o.optBoolean("form") && t.contains("__Q__")
                if (!formFound) t = originOf(s.url) + "/?s=__Q__"      // the common WordPress address
                knownTpl()?.let { t = it; formFound = true }        // a website with a known search address
                tpl = t
                firstTpl = t
                if (formFound) prefs.edit().putString("tpl2:" + originOf(s.url), t).apply()
                phase = 1
                load(searchUrl())
                next()
                return
            }

            // phase 1: read the result page
            val links = o.optJSONArray("links") ?: JSONArray()
            val count = links.length()
            if (count == lastCount) stable++ else { stable = 0; lastCount = count }
            val waited = now - pageStart
            // the website opened but shows an EMPTY search ("0 results for \"\""): it does not know this search address -> try the next one right away
            if (o.optBoolean("ec") && waited > 1_200 && nextAlt(true)) return
            // a page that keeps loading (ads, widgets) but already shows links that stopped changing is ready
            val ready = done || waited >= PAGE_MS || (waited > 2_500 && count > 0 && stable >= 2)
            if (!ready) { next(); return }

            val hits = rank(links, r, curUrl)
            if (hits.isNotEmpty() && ((stable >= 2 && waited > 1_200) || waited > PAGE_MS || (hits[0].best && stable >= 1 && waited > 800))) {
                if (!fromCache && !formFound) prefs.edit().putString("tpl2:" + originOf(s.url), tpl).apply()
                // the fast network step could not read this website: next time go straight to the browser
                if (fastTried) prefs.edit().putLong("wv:" + originOf(s.url), System.currentTimeMillis()).apply()
                verifyApi()
                finish("found", hits, curUrl)
                return
            }
            // pages built by JavaScript (spinner / skeleton, or almost no links yet) get more time before giving up
            val busy = o.optBoolean("busy")
            val grace = if (busy) 10_000L else if (count < 3) 6_500L else 3_000L
            if (hits.isEmpty() && ((stable >= 3 && waited > grace) || waited > maxOf(PAGE_MS, grace + 1_500L))) {
                val lastTerm = if (altTries > 0) minOf(r.terms.size, 2) else r.terms.size
                if (qi + 1 < lastTerm) {
                    qi++
                    load(searchUrl())
                    next()
                } else if (nextAlt(false)) {
                    // the detected search address showed nothing: the other common search addresses are being tried
                } else {
                    // a remembered address that shows almost nothing is probably out of date
                    if (fromCache) prefs.edit().remove("tpl2:" + originOf(s.url)).apply()
                    val base = if (firstTpl.contains("__Q__")) firstTpl else tpl
                    val link = base.replace("__Q__", URLEncoder.encode(r.terms[0], "UTF-8"))
                    val seen = (0 until minOf(count, 4)).joinToString(" | ") { i ->
                        val l = links.optJSONObject(i)
                        val x = l?.optString("t") ?: ""
                        (if (x.isNotEmpty()) x else (l?.optString("h") ?: "").trimEnd('/').substringAfterLast('/')).take(22)
                    }
                    finish("none", emptyList(), link, "links=" + count + " " + searchUrlFor(qi).take(110) + " | " + (if (formFound) "form" else "guess") + " | saw: " + seen)
                }
                return
            }
            next()
        }

        private fun searchUrlFor(i: Int): String =
            tpl.replace("__Q__", URLEncoder.encode(r.terms[i], "UTF-8"))

        // ---- check the real pages before showing a result

        @Volatile private var verifying = false
        private var vHits: List<Hit> = emptyList()
        private var vOk = BooleanArray(0)
        private var vLink = ""
        private var vDbg = ""
        private val verifyTimeout = Runnable { applyVerify() }

        /** A found link is opened in the background (top 3): if the page is readable and does not contain the title, it is dropped. */
        private fun verifyHits(hits: List<Hit>, link: String, dbg: String) {
            verifying = true
            // the hidden browser is not needed any more: free its slot for the next website
            ui.removeCallbacks(tick)
            val bw = w
            w = null
            if (bw != null) {
                try { bw.stopLoading() } catch (_: Throwable) {}
                try { bw.destroy() } catch (_: Throwable) {}
            }
            if (hasWeb) {
                hasWeb = false
                if (webActive > 0) webActive--
                pumpWeb()
            }
            vHits = hits
            vLink = link
            vDbg = dbg
            vOk = BooleanArray(hits.size) { true }      // not checked / not readable stays accepted
            val n = minOf(3, hits.size)
            val left = AtomicInteger(n)
            for (i in 0 until n) {
                pool.execute {
                    var good = true
                    try { good = pageHasTitle(hits[i].url, r) } catch (_: Throwable) {}
                    vOk[i] = good
                    if (left.decrementAndGet() == 0) ui.post { applyVerify() }
                }
            }
            ui.postDelayed(verifyTimeout, VERIFY_MS)
        }

        private fun applyVerify() {
            if (!verifying || !alive()) return
            verifying = false
            ui.removeCallbacks(verifyTimeout)
            val good = ArrayList<Hit>()
            val bad = ArrayList<Hit>()
            for (i in vHits.indices) (if (vOk[i]) good else bad).add(vHits[i])
            // every checked page said "not this title": keep them (the person decides) but never as "best"
            val out = if (good.isEmpty()) bad.map { Hit(it.title, it.url, it.score, false) } else good
            finishNow("found", out, vLink, vDbg)
        }

        fun finish(status: String, hits: List<Hit>, link: String, dbg: String = "") {
            if (dead) return
            if (status == "found" && hits.isNotEmpty() && alive()) {
                if (!verifying) verifyHits(hits, link, dbg)
                return
            }
            finishNow(status, hits, link, dbg)
        }

        private fun finishNow(status: String, hits: List<Hit>, link: String, dbg: String = "") {
            if (dead) return
            val wasAlive = alive()
            kill()
            active.remove(this)
            if (wasAlive) {
                if (status == "found" || status == "none" || status == "error") {
                    // a website that fails is asked last next time
                    val took = if (status == "error") 20_000L else System.currentTimeMillis() - born0
                    try { prefs.edit().putLong("ms:" + originOf(s.url), took).apply() } catch (_: Throwable) {}
                    // site score: +1 for a real result, -1 for nothing (stays between -6 and +8)
                    try {
                        val k = "sc:" + originOf(s.url)
                        val v = prefs.getInt(k, 0)
                        prefs.edit().putInt(k, if (status == "found") minOf(8, v + 1) else maxOf(-6, v - 1)).apply()
                    } catch (_: Throwable) {}
                }
                emit(r.run, s, status, hits, link, dbg)
                if (status == "found" && hits.isNotEmpty()) { val hu = hits[0].url; ui.post { harvest(r.run, s, hu) } }
                pump()
            }
        }

        fun kill() {
            dead = true
            fastActive = false
            ui.removeCallbacks(tick)
            ui.removeCallbacks(fastTimeout)
            ui.removeCallbacks(verifyTimeout)
            webWait.remove(this)
            val v = w
            w = null
            if (v != null) {
                try { v.stopLoading() } catch (_: Throwable) {}
                try { v.destroy() } catch (_: Throwable) {}
            }
            if (hasWeb) {
                hasWeb = false
                if (webActive > 0) webActive--
                pumpWeb()
            }
        }
    }

    // ------------------------------------------------------------------ matching

    /** Keeps only the links whose text is really this title, best first (max 4). Only a verified link gets "best". */
    private fun rank(links: JSONArray, r: Req, pageUrl: String): List<Hit> {
        val queries = r.queries
        val year = r.year
        class Cand(val hit: Hit, val yearBad: Boolean, val exact: Boolean)
        val best = HashMap<String, Cand>()
        for (i in 0 until links.length()) {
            val l = links.optJSONObject(i) ?: continue
            val u = l.optString("h")
            val t = l.optString("t")
            val t2 = l.optString("a")
            if (u.isEmpty() || u == pageUrl) continue
            if (SEARCH_URL.containsMatchIn(u) || SEARCH_TEXT.containsMatchIn(t)) continue   // a search page, not a video page
            if (offSite(u, pageUrl) && (r.kind == "adult" || TRACKER_PATH.containsMatchIn(u.substringAfter("://").substringAfter('/', "")))) continue   // an advert / tracker of another website, never the video page
            val slug = slugOf(u)
            if (t.isEmpty() && t2.isEmpty() && slug.isEmpty()) continue
            var sc = 0
            var shown = if (t.isNotEmpty()) t else if (t2.isNotEmpty()) t2 else slug
            for (q in queries) {
                val s1 = if (t.isEmpty()) 0 else score(q, year, t)
                val s2 = if (t2.isEmpty()) 0 else score(q, year, t2)
                val s3 = if (slug.isEmpty()) 0 else maxOf(0, score(q, year, slug) - 5)
                if (s1 > sc) { sc = s1; shown = t }
                if (s2 > sc) { sc = s2; shown = t2 }
                if (s3 > sc) { sc = s3; shown = if (t.isNotEmpty() && !GENERIC_ALT.containsMatchIn(t)) t else slug }
            }
            // a long title: a link that holds only the first words of it still counts, but weaker
            for (q in r.shorts) {
                val pen = if (norm(q).split(' ').size >= 5) 12 else 20
                val w1 = if (t.isEmpty()) 0 else maxOf(0, score(q, year, t) - pen)
                val w2 = if (t2.isEmpty()) 0 else maxOf(0, score(q, year, t2) - pen)
                val w3 = if (slug.isEmpty()) 0 else maxOf(0, score(q, year, slug) - pen - 5)
                if (w1 > sc) { sc = w1; shown = t }
                if (w2 > sc) { sc = w2; shown = t2 }
                if (w3 > sc) { sc = w3; shown = if (t.isNotEmpty() && !GENERIC_ALT.containsMatchIn(t)) t else slug }
            }
            // a code the person typed (SORA-552) found in the link text or address = the exact page
            val codeHit = r.code.isNotEmpty() && (codeMatch(r.code, t) || codeMatch(r.code, t2) || codeMatch(r.code, slug))
            var loose = false
            if (sc < MIN_SCORE && !codeHit) {
                // adult: other people rename / rewrite titles, so a link that looks like a video page is kept and the app compares the description
                if (r.kind == "adult" && (slug.split(' ').size >= 4 || shown.trim().split(Regex("\\s+")).size >= 4)) { sc = 30; loose = true } else continue
            }
            var yearBad = false
            if (codeHit) {
                // 1st priority: the code is right. 2nd priority: the title also has an uncensored / reduced-mosaic word -> goes first
                sc = if (hasMosaicWord(t) || hasMosaicWord(t2) || hasMosaicWord(slug)) 100 else 99
            } else {
                val adj = adjust(r, shown, sc, queries)
                sc = adj.first
                yearBad = adj.second
                if (loose && sc < 30) sc = 30
            }
            val old = best[u]
            if (old == null || old.hit.score < sc) best[u] = Cand(Hit(shown.take(140), u, sc), yearBad, codeHit)
        }
        val sorted = best.values.filter { it.hit.score >= 30 }.sortedByDescending { it.hit.score }.take(if (r.kind == "adult") 6 else 4)
        if (sorted.isEmpty()) return emptyList()
        val top = sorted[0]
        val second = sorted.getOrNull(1)
        val ok = top.exact || (top.hit.score >= 80 && !top.yearBad &&
            (second == null || top.hit.score - second.hit.score >= 6 || second.yearBad))
        return sorted.mapIndexed { idx, c -> if (idx == 0 && ok) Hit(c.hit.title, c.hit.url, c.hit.score, true) else c.hit }
    }

    /** True when [text] has one of the uncensored / reduced-mosaic words (second priority after the code). */
    private fun hasMosaicWord(text: String): Boolean {
        if (text.isEmpty()) return false
        for (k in MOSAIC_WORDS) if (hasPhrase(k, text)) return true
        return false
    }

    /** True when [u] is on another website than [base] (www. and other sub-domains of the same website are the same). */
    private fun offSite(u: String, base: String): Boolean {
        return try {
            val h1 = URI(u).host?.lowercase() ?: return false
            val h2 = URI(base).host?.lowercase() ?: return false
            fun reg(h: String): String { val p = h.split('.'); return if (p.size <= 2) h else p.takeLast(2).joinToString(".") }
            reg(h1) != reg(h2)
        } catch (_: Throwable) { false }
    }

    /** kind 0 = letters + number (SORA-552, HEYZO-1234), 1 = FC2-PPV-1234567, 2 = date style (010120-001). */
    private class Code(val kind: Int, val a: String, val b: String)

    private fun parseCode(c: String): Code? {
        val t = c.trim()
        if (t.isEmpty()) return null
        FC2_RE.matchEntire(t)?.let { return Code(1, "fc2", it.groupValues[1]) }
        DATE_RE.matchEntire(t)?.let { return Code(2, it.groupValues[1], it.groupValues[2]) }
        CODE_PARTS.matchEntire(t)?.let { return Code(0, it.groupValues[1].lowercase(), it.groupValues[2]) }
        return null
    }

    /** A title that starts with a code ("BDST-131 - ...", "FC2-PPV-1234567 ...", "010120-001 ...") -> the code, else "". */
    private fun leadCode(title: String): String {
        FC2_LEAD.find(title)?.let { return "FC2-PPV-" + it.groupValues[1] }
        DATE_LEAD.find(title)?.let { return it.groupValues[1] + "-" + it.groupValues[2] }
        CODE_LEAD.find(title)?.let { return it.groupValues[1].uppercase() + "-" + it.groupValues[2] }
        return ""
    }

    /** The code of a JAV title, also when tags come first ("[Reducing Mosaic]MISM-136 ...") or it sits later ("Title (MISM-136)"). */
    private fun codeIn(raw: String): String {
        val t = raw.trim()
        if (t.isEmpty()) return ""
        val stripped = t.replace(Regex("^(\\s*[\\[(\u3010][^\\])\u3011]*[\\])\u3011])+\\s*"), "")
        leadCode(stripped).let { if (it.isNotEmpty()) return it }
        FC2_ANY.find(t)?.let { return "FC2-PPV-" + it.groupValues[1] }
        CODE_ANY.find(t)?.let { return it.groupValues[1].uppercase() + "-" + it.groupValues[2] }
        return ""
    }

    /** The same code written the ways websites search it: SORA-552 / SORA552 / SORA 552. */
    private fun codeVariants(c: String): List<String> {
        val p = parseCode(c) ?: return listOf(c)
        return when (p.kind) {
            1 -> listOf("FC2-PPV-" + p.b, "FC2 PPV " + p.b, p.b)
            2 -> listOf(p.a + "-" + p.b, p.a + "_" + p.b, p.a + " " + p.b)
            else -> {
                val l = p.a.uppercase()
                listOf(l + "-" + p.b, l + p.b, l + " " + p.b)
            }
        }
    }

    /** True when [text] holds this exact code in any common writing: SORA-552, SORA552, SORA 552, SORA-00552. */
    private fun codeMatch(code: String, text: String): Boolean {
        if (text.isEmpty()) return false
        val p = parseCode(code) ?: return hasPhrase(code, text)
        val c = norm(text).split(' ').filter { it.isNotEmpty() }
        if (p.kind == 1) return c.any { it == p.b }
        if (p.kind == 2) {
            val nb = p.b.trimStart('0')
            if (c.any { it == p.a + p.b }) return true
            for (i in 0 until c.size - 1) if (c[i] == p.a && c[i + 1].trimStart('0') == nb) return true
            return false
        }
        val letters = p.a
        val num = p.b.trimStart('0')
        if (num.isEmpty()) return false
        for (i in c.indices) {
            val t = c[i]
            if (t == letters && i + 1 < c.size && c[i + 1].trimStart('0') == num) return true
            if (t.length > letters.length && t.startsWith(letters)) {
                val rest = t.substring(letters.length)
                if (rest.all { it.isDigit() } && rest.trimStart('0') == num) return true
            }
        }
        return false
    }

    /** Japanese spelling variants written the same way (Ou/Oo/O, Wo/O, Tsu/Tu, Shi/Si...): compared after folding. */
    private fun fold(t: String): String {
        if (t.length < 4) return t
        return t.replace("ou", "o").replace("oo", "o").replace("uu", "u").replace("wo", "o")
            .replace("tsu", "tu").replace("shi", "si").replace("chi", "ti").replace("ji", "zi")
    }

    /** True when the words of [phrase] appear next to each other (in that order) in [text]. */
    private fun hasPhrase(phrase: String, text: String): Boolean {
        if (text.isEmpty()) return false
        val p = norm(phrase).split(' ').filter { it.isNotEmpty() }
        if (p.isEmpty()) return false
        val c = norm(text).split(' ').filter { it.isNotEmpty() }
        if (c.size < p.size) return false
        for (i in 0..c.size - p.size) {
            var all = true
            for (j in p.indices) if (c[i + j] != p[j]) { all = false; break }
            if (all) return true
        }
        return glued(p, c)
    }

    /** Checks the year, season, sequel number and episodes of a link against the real show. Returns (score, yearMismatch). */
    private fun adjust(r: Req, text: String, base: Int, queries: List<String>): Pair<Int, Boolean> {
        var sc = base
        var yearBad = false
        val qNorm = queries.joinToString(" ") { norm(it) }
        val qTokens = qNorm.split(' ').filter { it.isNotEmpty() }.toHashSet()

        // year: the link must be the same year. A year that is part of the title itself is ignored.
        if (r.year.length == 4) {
            val ys = YEAR_RE.findAll(text).map { it.value }.filter { it !in qTokens }.toList()
            if (ys.isNotEmpty()) {
                if (r.year in ys || (r.year2.length == 4 && r.year2 in ys)) sc += 15
                else {
                    val ry = r.year.toIntOrNull() ?: 0
                    val ry2 = r.year2.toIntOrNull()
                    val diff = ys.mapNotNull { it.toIntOrNull() }.minOfOrNull { y -> minOf(Math.abs(y - ry), if (ry2 != null) Math.abs(y - ry2) else 99) } ?: 99
                    if (diff <= 1) sc -= 8 else { sc -= 40; yearBad = true }
                }
            }
        }

        // sequel number in the title part: "Fights Break Sphere 2" is not "Fights Break Sphere"
        val cut = text.indexOfFirst { it == '(' || it == '[' }
        val head = if (cut > 0) text.substring(0, cut) else text
        val extraNum = norm(head).split(' ').any { it.length in 1..2 && it.all { ch -> ch.isDigit() } && it !in qTokens }
        if (extraNum) sc -= 30

        // season / episodes (series only)
        val isSeries = r.kind == "tv" || r.kind == "anime"
        val m = SEASON_RANGE_RE.find(text)
        val single = SEASON_ONE_RE.find(text)
        var lo = 0
        var hi = 0
        if (m != null) { lo = m.groupValues[1].toIntOrNull() ?: 0; hi = m.groupValues[2].toIntOrNull() ?: 0 }
        else if (single != null) { lo = (single.groupValues[1].ifEmpty { single.groupValues[2] }).toIntOrNull() ?: 0; hi = lo }
        if (r.kind == "movie" && lo > 0) sc -= 20
        if (isSeries && r.season > 0) {
            // the person chose a season: that season (or a pack that holds it) wins, other seasons go last
            if (lo > 0) { if (r.season in lo..maxOf(lo, hi)) sc += 15 else sc -= 45 }
            else if (r.season >= 2) sc -= 12
        } else if (isSeries && lo >= 2) sc -= if (r.seasons <= 1) 25 else 10
        if (isSeries && r.eps >= 6) {
            val em = EP_RANGE_RE.find(text)
            if (em != null) {
                val last = em.groupValues[1].toIntOrNull() ?: 0
                if (last == r.eps) sc += 8
                else if (last > 0 && (last < r.eps / 2 || last > r.eps * 3 / 2)) sc -= 8
            }
        }
        return Pair(maxOf(0, minOf(100, sc)), yearBad)
    }

    /** Lower case, no accents, only letters / digits. Roman numerals (II, III, IV...) become numbers (2, 3, 4...). */
    private fun norm(x: String): String {
        val d = Normalizer.normalize(x, Normalizer.Form.NFD).replace(MARKS, "")
        val n = d.lowercase().replace(NON_WORD, " ").trim()
        if (n.indexOf(' ') < 0 && ROMAN[n] == null) return n
        return n.split(' ').joinToString(" ") { ROMAN[it] ?: it }
    }

    private fun isNoiseToken(t: String): Boolean {
        if (t in STOP || t in NOISE) return true
        if (NOISE_PATTERN.matches(t)) return true
        if (t.length == 4 && (t.startsWith("19") || t.startsWith("20")) && t.all { it.isDigit() }) return true
        return false
    }

    /** True when two longer words differ by one letter only (a typo): "pokemon" ~ "pokmon". */
    private fun near(a: String, b: String): Boolean {
        if (a.length < 6 || b.length < 6 || a[0] != b[0]) return false
        val d = a.length - b.length
        if (d > 1 || d < -1) return false
        var i = 0
        var j = 0
        var edits = 0
        while (i < a.length && j < b.length) {
            if (a[i] == b[j]) { i++; j++; continue }
            edits++
            if (edits > 1) return false
            if (a.length > b.length) i++ else if (a.length < b.length) j++ else { i++; j++ }
        }
        edits += (a.length - i) + (b.length - j)
        return edits <= 1
    }

    /** 0 = not this title. Higher = closer. */
    private fun score(query: String, year: String, candidate: String): Int {
        val qt = norm(query).split(' ').filter { it.isNotEmpty() && it !in STOP }
        if (qt.isEmpty()) return 0
        val raw = norm(candidate).split(' ').filter { it.isNotEmpty() }
        // a word of the title itself ("All of Us Are Dead", "Anime Gataris") is never treated as page noise
        val qset = qt.toHashSet()
        val ct = raw.filter { it in qset || !isNoiseToken(it) }
        val set = ct.toHashSet()
        val folded = ct.map { fold(it) }.toHashSet()
        var hit = qt.count { it in set || fold(it) in folded || (it.length >= 6 && ct.any { c -> near(it, c) }) }
        if (hit < qt.size && glued(qt, ct)) hit = qt.size
        val cov = hit.toDouble() / qt.size
        val need = if (qt.size <= 3) 1.0 else 0.8
        if (cov < need) return 0
        val tight = qt.size.toDouble() / maxOf(ct.size, qt.size)
        var s = (55 * cov + 35 * tight).toInt()
        if (year.length == 4 && raw.contains(year)) s += 10
        return minOf(100, s)
    }

    /**
     * A long title (6+ real words) is searched shorter too: the part before " - " / ":" / "|", the first 5 words
     * and the first 3 words. Websites often cut or change long titles, so the full title finds nothing there.
     */
    private fun shortVariants(t: String): List<String> {
        val base = t.replace(Regex("\\[[^\\]]*\\]|\\([^)]*\\)"), " ").replace(Regex("\\s+"), " ").trim()
        val out = ArrayList<String>()
        val sig = norm(base).split(' ').count { it.isNotEmpty() && it !in STOP }
        if (sig < 6) return out
        val words = base.split(' ').filter { it.isNotEmpty() }
        fun add(x: String) {
            val v = x.trim().trimEnd('-', ':', '|', ',', '.', ' ')
            val n = norm(v).split(' ').filter { it.isNotEmpty() && it !in STOP }
            if (n.size >= 3 && norm(v) != norm(t) && out.none { norm(it) == norm(v) }) out.add(v)
        }
        val sep = Regex("\\s[-\u2013\u2014|:]\\s|:\\s|\\s\\|\\s").find(base)
        if (sep != null && sep.range.first > 0) add(base.substring(0, sep.range.first))
        add(words.take(5).joinToString(" "))
        add(words.take(3).joinToString(" "))
        return out
    }

    /** "Title 2nd Season: Subtitle" -> "Title" (an extra, wider search word). */
    private fun simplify(q: String): String {
        var x = q.replace(
            Regex("(?i)\\b(\\d+(st|nd|rd|th)\\s+season|season\\s*\\d+|part\\s*\\d+|cour\\s*\\d+|final\\s+season|the\\s+movie)\\b"),
            " "
        )
        val c = x.indexOfAny(charArrayOf(':', '\u2013', '\u2014'))
        if (c > 3) x = x.substring(0, c)
        return x.replace(Regex("\\s+"), " ").trim()
    }

    /** The readable part of a link address: /watch/sora-no-method.html -> "sora no method". */
    private fun slugOf(u: String): String {
        val seg = try {
            Uri.parse(u).pathSegments.lastOrNull { it.isNotBlank() }
        } catch (_: Throwable) {
            null
        } ?: return ""
        val x = seg.substringBeforeLast('.').replace('-', ' ').replace('_', ' ').trim()
        if (x.length < 3 || x.all { it.isDigit() || it == ' ' }) return ""
        return x
    }

    /** True when the title's words, written together, equal some neighbouring page words ("rezero" = "re" + "zero"). */
    private fun glued(qt: List<String>, ct: List<String>): Boolean {
        val sq = qt.joinToString("")
        if (sq.length < 4) return false
        for (i in ct.indices) {
            val sb = StringBuilder()
            for (j in i until ct.size) {
                sb.append(ct[j])
                if (sb.length >= sq.length) {
                    if (sb.toString() == sq) return true
                    break
                }
            }
        }
        return false
    }

    private fun originOf(u: String): String {
        val p = Uri.parse(u)
        return (p.scheme ?: "https") + "://" + (p.authority ?: u)
    }

    companion object {
        // websites whose search address is known for sure (Nightflix: its search page is a JavaScript page, the address cannot be guessed)
        private val KNOWN_TPL = mapOf(
            "nightflix.st" to "/search?q=__Q__",
            "xvideos.com" to "/?k=__Q__",
            "xnxx.com" to "/search/__Q__",
            "pornhub.com" to "/video/search?search=__Q__",
            "eporner.com" to "/search/__Q__/",
            "porntrex.com" to "/search/__Q__/"
        )
        // runs inside the page: collects other-website player addresses (servers) as [{t,u}]
        private val HARVEST_JS = """
(function(){var out=[],seen={},h=location.hostname.replace(/^www\./,'');
function add(t,u){try{if(!u)return;if(/^\s*(share|whatsapp|reddit|pinterest|facebook|twitter|telegram|tumblr|linkedin|messenger|email|copy|tweet|pin it)/i.test(String(t||'')))return;if(u.indexOf('//')===0)u='https:'+u;if(!/^https?:\/\//i.test(u))return;var x=new URL(u);var xh=x.hostname.replace(/^www\./,'');if(xh===h)return;if(/youtube|youtu\.be|google|facebook|twitter|discord|telegram|t\.me|instagram|doubleclick|gstatic|cloudflare|whatsapp|wa\.me|reddit|pinterest|linkedin|tumblr|vk\.com|snapchat|tiktok|messenger|line\.me|x\.com|bit\.ly|sharethis|addthis|paypal|patreon|ko-fi|buymeacoffee/i.test(xh))return;if(seen[u])return;seen[u]=1;out.push({t:String(t||'').replace(/\s+/g,' ').trim().slice(0,40),u:u})}catch(e){}}
var attrs=['data-provider-url','data-embed','data-embed-url','data-iframe','data-server-url','data-src','data-url','data-link','data-video'];
var els=document.querySelectorAll('[data-provider-url],[data-embed],[data-embed-url],[data-iframe],[data-server-url],[data-src],[data-url],[data-link],[data-video]');
for(var i=0;i<els.length&&out.length<40;i++){var e=els[i];if(e.closest&&e.closest('[class*=share],[id*=share],[class*=social],[id*=social],[class*=follow]'))continue;if(e.tagName==='IMG'||e.tagName==='SCRIPT'||e.tagName==='LINK')continue;for(var k=0;k<attrs.length;k++){var v=e.getAttribute(attrs[k]);if(v){add(e.textContent||e.getAttribute('title')||e.getAttribute('aria-label'),v);break}}}
var fr=document.querySelectorAll('iframe[src]');for(var j=0;j<fr.length;j++)add('Player',fr[j].getAttribute('src'));
for(var j2=0;j2<fr.length;j2++){var ms=/player[.]php[?]v=([A-Za-z0-9_-]+)/.exec(fr[j2].getAttribute('src')||'');if(ms&&/moviekhhd[.]/i.test(h))add('Abyss','https://abyssplayer.com/?v='+ms[1])}
return JSON.stringify(out.slice(0,12))})()
"""
        // runs inside the page: presses every server of a drop-down and reads the player address each one opens (window.__hv2)
        private val HARVEST_DD_JS = """
(function(){window.__hv2=[];window.__hvd=0;
var sel=document.querySelector('[aria-haspopup="listbox"]');
var bts=document.querySelectorAll('button.btn-server');
if(!sel&&!bts.length){window.__hvd=1;return 'none'}
function sleep(ms){return new Promise(function(r){setTimeout(r,ms)})}
function host(u){try{return new URL(u).hostname.replace(/^www\./,'')}catch(e){return ''}}
function frame(){var f=document.querySelectorAll('iframe[src]');for(var i=0;i<f.length;i++){var s=f[i].getAttribute('src');if(s&&/^https?:/i.test(s)&&host(s)!==host(location.href))return s}return ''}
function nameOf(o){var t='';for(var i=0;i<o.childNodes.length;i++){if(o.childNodes[i].nodeType===3)t+=o.childNodes[i].textContent}t=t.replace(/\s+/g,' ').trim();if(!t){var sp=o.querySelector('span,b,strong');t=String(sp?sp.textContent:o.textContent).replace(/\s+/g,' ').trim()}return t.slice(0,30)}
(async function(){try{
if(!sel){for(var q=0;q<bts.length&&q<10;q++){var b=bts[q];var nm=nameOf(b);b.click();await sleep(1800);var uu=frame();if(uu&&nm)window.__hv2.push({t:nm,u:uu,k:0})}window.__hvd=1;return}
var cur=nameOf(sel);
sel.click();await sleep(500);
var n=document.querySelectorAll('[role=option]').length;
for(var i=0;i<n&&i<14;i++){
var opts=document.querySelectorAll('[role=option]');
if(!opts.length){sel.click();await sleep(500);opts=document.querySelectorAll('[role=option]')}
var o=opts[i];if(!o)break;
var name=nameOf(o);
var k4=!!o.querySelector('[title*="4K"]')||/\b4K\b/.test(o.textContent);
o.click();await sleep(1800);
var u=frame();
if(u&&name)window.__hv2.push({t:name,u:u,k:k4?1:0});
sel.click();await sleep(500)}
var back=document.querySelectorAll('[role=option]');
for(var j=0;j<back.length;j++){if(nameOf(back[j])===cur){back[j].click();break}}
}catch(e){}
window.__hvd=1})();
return 'started'})()
"""
        private const val MAX_PARALLEL = 12          // websites searched at the same time (most need no browser)
        private const val MAX_WEB = 4               // hidden browsers open at the same time (they are heavy)
        private const val TOTAL_MS = 55_000L       // one website gets this much time in total (browser step)
        private const val FAST_MS = 4_000L         // the fast network step gets this much time before the browser takes over
        private const val WV_FLAG_MS = 7L * 24 * 3600 * 1000   // a website that needed the browser is opened with the browser for a week
        private const val MAX_BODY = 1_500_000
        private const val ALT_MAX = 7             // other common search addresses tried when the detected one shows nothing
        private const val ECHO_MAX = 10           // extra addresses allowed when the website shows an empty search (they are dropped in ~1 second each)
        private const val PAGE_MS = 8_000L        // one page gets this much time to finish loading
        private const val CHALLENGE_MS = 10_000L   // wait this long for a "checking your browser" page to pass
        private const val MIN_SCORE = 50
        private const val VERIFY_MS = 7_000L      // the background page check gets this long, then the result is shown as it is
        private val DROP_SCRIPT = Regex("(?is)<(script|style|noscript)\\b.*?</\\1\\s*>")
        private val TAGS = Regex("(?s)<[^>]+>")
        private val JSON_TITLE = listOf("title", "name", "post_title", "original_title", "original_name", "label")
        private val JSON_URL = listOf("url", "link", "permalink", "href", "path")
        private val STATIC_EXT = listOf(".js", ".css", ".png", ".jpg", ".jpeg", ".webp", ".gif", ".svg", ".ico", ".mp4", ".m3u8", ".ts", ".woff", ".woff2", ".ttf", ".map")
        private const val POLL_MS = 400L
        private val CODE_ANY = Regex("(?<![A-Za-z0-9])([A-Za-z]{2,8})-(\\d{2,5})(?![A-Za-z0-9])")
        private val FC2_ANY = Regex("(?i)(?<![A-Za-z0-9])FC2[-_ ]?PPV[-_ ]?(\\d{6,8})(?!\\d)")
        private val CODE_LEAD = Regex("^\\s*([A-Za-z]{2,8})-?(\\d{2,5})(?![A-Za-z0-9])")
        private val MOSAIC_WORDS = listOf(
            "reducing mosaic", "reduce mosaic", "uncensored", "decensored", "uncensor", "decensor",
            "decensored edit", "uncensored edit", "uncensored leak", "decensored leak"
        )
        private val FC2_RE = Regex("(?i)^FC2[-_ ]?(?:PPV)?[-_ ]?(\\d{6,8})$")
        private val DATE_RE = Regex("^(\\d{6})[-_ ](\\d{2,4})$")
        private val FC2_LEAD = Regex("(?i)^\\s*FC2[-_ ]?(?:PPV)?[-_ ]?(\\d{6,8})(?!\\d)")
        private val DATE_LEAD = Regex("^\\s*(\\d{6})[-_ ](\\d{2,4})(?!\\d)")
        private val CODE_PARTS =Regex("^([A-Za-z]{2,8})[- ]?(\\d{2,5})$")
        private val CODE_RE =Regex("^[A-Za-z]{2,6}[- ]?\\d{2,5}$")

        private val BLOCKED_EXT = listOf(".mp4", ".webm", ".m3u8", ".ts", ".mp3", ".woff", ".woff2", ".ttf", ".otf")
        // advertising / tracking hosts: never needed to read a search page
        private val AD_HOSTS = listOf(
            "doubleclick.net", "googlesyndication.com", "googletagmanager.com", "google-analytics.com",
            "googleadservices.com", "adsterra", "popads.net", "popcash.net", "propellerads", "exoclick",
            "juicyads", "histats.com", "hotjar.com", "clarity.ms", "mc.yandex", "connect.facebook.net",
            "adnxs.com", "taboola.com", "outbrain.com", "a-ads.com", "clickadu", "hilltopads", "onclickads", "adsco.re"
        )
        private val YEAR_RE = Regex("(?<!\\d)(19|20)\\d{2}(?!\\d)")
        private val SEASON_RANGE_RE = Regex("(?i)(?:season|seasons|\\bs)\\s*0*(\\d{1,2})\\s*(?:-|\u2013|to)\\s*s?0*(\\d{1,2})")
        private val SEASON_ONE_RE = Regex("(?i)(?:season\\s*0*(\\d{1,2})|\\bs0*(\\d{1,2})(?:e\\d+)?\\b)")
        private val EP_RANGE_RE = Regex("(?i)\\bep(?:isodes?|i)?\\s*0*\\d{1,3}\\s*(?:-|\u2013|to)\\s*0*(\\d{1,3})")
        private val MARKS = Regex("\\p{M}+")
        private val NON_WORD = Regex("[^\\p{L}\\p{N}]+")
        private val NOISE_PATTERN = Regex("^(s\\d{1,2}|e\\d{1,3}|s\\d{1,2}e\\d{1,3}|\\d{3,4}p|\\d+mb|\\d+gb)$")
        private val ROMAN = mapOf(
            "ii" to "2", "iii" to "3", "iv" to "4", "vi" to "6", "vii" to "7", "viii" to "8", "ix" to "9"
        )
        private val STOP = setOf("the", "a", "an", "of", "and")
        private val NOISE = setOf(
            "full", "movie", "movies", "film", "download", "downloads", "watch", "online", "free", "hd", "hdrip",
            "webrip", "web", "dl", "bluray", "brrip", "dvdrip", "hindi", "dubbed", "dual", "audio", "english",
            "eng", "sub", "subs", "subtitle", "subtitles", "esub", "bengali", "bangla", "tamil", "telugu",
            "4k", "x264", "x265", "hevc", "season", "seasons", "series", "episode", "episodes", "all", "complete",
            "bd", "org", "uncut", "unrated", "korean", "chinese", "japanese", "drama", "anime", "kdrama", "cdrama"
        )

        // reading a page's HTML without a browser (fast step)
        private val WS = Regex("\\s+")
        private val CHALLENGE_BODY = Regex("(?i)just a moment|attention required|checking your browser|verify you are human|id=\"cf-challenge|cf-challenge-running")
        private val DROP_BLOCKS = Regex("(?is)<(script|style|noscript|nav|footer)\\b.*?</\\1\\s*>")
        private val ANCHOR = Regex("(?is)<a\\b([^>]*)>(.*?)</a\\s*>")
        private val HREF = Regex("(?is)\\bhref\\s*=\\s*(\"([^\"]*)\"|'([^']*)')")
        private val TITLE_ATTR = Regex("(?is)\\btitle\\s*=\\s*\"([^\"]*)\"")
        private val HEADING = Regex("(?is)<(h[1-5])\\b[^>]*>(.*?)</\\1\\s*>")
        private val IMG_ALT = Regex("(?is)<img\\b[^>]*?\\balt\\s*=\\s*\"([^\"]*)\"")
        // a link that is itself a search page (its address or its text says "search results") is never the video page
        private val SEARCH_URL = Regex("(?i)[?&](s|q|query|search|keyword|keywords|kw|searchword)=|/(search|suche|recherche)([/?_.-]|$)")
        private val SEARCH_TEXT = Regex("(?i)^\\s*(search results?\\b|search for\\b|results? for\\b|\u691c\u7d22\u7d50\u679c|\u641c\u7d22\u7ed3\u679c|\u641c\u5c0b\u7d50\u679c)")
        private val TRACKER_PATH = Regex("(?i)^/?(track|tracker|click|out|redirect|aff|affiliate|banner)(/|\\?|$)")
        private val BAD_PATH = Regex("(?i)/(category|tag|tags|genre|genres|page|author|wp-login|login|register|contact|about|dmca|privacy|faq|year|country|quality|network|studio|actress|actresses|actor|actors|idol|idols|label|labels|director|directors|maker|makers|performer|performers|pornstar|pornstars)(/|$)")
        // WordPress featured images carry alt="Featured Image" — that is not a title (same reject as the JS tbParse P1 fix, 2026-12-05). A generic alt must never become the shown title.
        private val GENERIC_ALT = Regex("^(featured image|thumbnail|thumb|poster|image|photo|cover|featured)$", RegexOption.IGNORE_CASE)

        // Finds the website's own search form and turns it into an address with __Q__ for the title.
        private val FORM_JS = """
(function(){try{
var t=document.title||'';
var thin=((document.body&&document.body.innerText)||'').length<1500;
var ch=/just a moment|attention required|checking your browser|verify you are human|security check|are you human/i.test(t)||(thin&&!!document.querySelector('#challenge-form,#cf-challenge-running,.cf-turnstile,iframe[src*="challenges.cloudflare"],iframe[src*="recaptcha"],iframe[src*="hcaptcha"],.g-recaptcha,.h-captcha'));
var done=document.readyState==='complete';
var tpl='',form=0;
var inp=document.querySelector('form input[type=search],form input[name=s],form input[name=q],form input[name=query],form input[name=search],form input[name=keyword],form input[name=keywords],form input[name=k],form input[name=term]');
if(!inp){var all=document.querySelectorAll('form input[type=text],form input:not([type])');for(var i=0;i<all.length;i++){var p=(all[i].placeholder||'')+' '+(all[i].getAttribute('aria-label')||'')+' '+(all[i].name||'');if(/search|find|query/i.test(p)){inp=all[i];break}}}
if(inp&&inp.form&&inp.name){var f=inp.form;if(((f.getAttribute('method')||'get')+'').toLowerCase()==='get'){var u=new URL(f.getAttribute('action')||location.href,location.href);u.search='';u.hash='';var els=f.elements;for(var j=0;j<els.length;j++){var e=els[j];if(!e.name||e.disabled)continue;var ty=(e.type||'').toLowerCase();if(e===inp){u.searchParams.append(e.name,'__Q__');continue}if(ty==='submit'||ty==='button'||ty==='file'||ty==='image'||ty==='reset')continue;if((ty==='checkbox'||ty==='radio')&&!e.checked)continue;u.searchParams.append(e.name,e.value||'')}tpl=u.href;form=1}}
if(!tpl){var ls=document.querySelectorAll('script[type="application/ld+json"]');for(var k=0;k<ls.length&&!tpl;k++){try{var st=[JSON.parse(ls[k].textContent)];while(st.length&&!tpl){var n=st.pop();if(!n||typeof n!=='object')continue;if(Array.isArray(n)){for(var m=0;m<n.length;m++)st.push(n[m]);continue}var pa=n.potentialAction;if(pa){var pl=Array.isArray(pa)?pa:[pa];for(var q=0;q<pl.length;q++){var tg=pl[q]&&pl[q].target;var ut=typeof tg==='string'?tg:(tg&&(tg.urlTemplate||tg.url));if(ut&&ut.indexOf('http')===0&&/\{[^}]+\}/.test(ut)){tpl=ut.replace(/\{[^}]+\}/,'__Q__');form=1;break}}}for(var key in n){if(n[key]&&typeof n[key]==='object')st.push(n[key])}}}catch(e){}}}
return JSON.stringify({ch:ch,done:done,u:location.href,tpl:tpl,form:form})}catch(e){return JSON.stringify({ch:false,done:false,err:String(e)})}})()
"""

        // Reads the links of a result page (menus, sidebars and footers are skipped).
        private val SCAN_JS = """
(function(){try{
var t=document.title||'';
var thin=((document.body&&document.body.innerText)||'').length<1500;
var ch=/just a moment|attention required|checking your browser|verify you are human|security check|are you human/i.test(t)||(thin&&!!document.querySelector('#challenge-form,#cf-challenge-running,.cf-turnstile,iframe[src*="challenges.cloudflare"],iframe[src*="recaptcha"],iframe[src*="hcaptcha"],.g-recaptcha,.h-captcha'));
var done=document.readyState==='complete';
var out=[],seen={};
var busy=!!document.querySelector('[class*="skeleton" i],[class*="spinner" i],[class*="loading" i],[class*="loader" i],[aria-busy="true"]');
try{if(!window.__sc){window.__sc=1;window.scrollTo(0,document.body.scrollHeight)}}catch(e){}
var ec=false;try{ec=/(?:results?\s+(?:found\s+)?for|search(?:ed)?\s+for)\s*["“”‘’']{2}(?!\w)/i.test(((document.body&&document.body.innerText)||'').slice(0,4000))}catch(e){}
var as=document.querySelectorAll('a[href]');
var bad=/\/(category|tag|tags|genre|genres|page|author|wp-login|login|register|contact|about|dmca|privacy|faq|year|country|quality|network|studio)(\/|$)/i;
for(var i=0;i<as.length&&out.length<400;i++){var a=as[i];var h=a.href||'';if(!/^https?:/i.test(h))continue;
if(a.closest('nav,footer,.menu,.navbar,#menu,#footer'))continue;
if(a.closest('header,#header,.header')&&!a.closest('article,.post,.item,.entry,.result,[class*="result"],[class*="card"]'))continue;
var u;try{u=new URL(h)}catch(e){continue}u.hash='';var key=u.href;if(seen[key])continue;
if(u.pathname==='/'||u.pathname==='')continue;if(bad.test(u.pathname))continue;if(key===location.href)continue;
var hd=a.querySelector('h1,h2,h3,h4,h5,.title,.name');var im=a.querySelector('img');
var tx=((hd&&hd.textContent)||a.getAttribute('title')||a.textContent||'').replace(/\s+/g,' ').trim();
if(tx.length<2||tx.length>220){var alt=((im&&(im.alt||im.title))||a.getAttribute('aria-label')||'')+'';alt=alt.replace(/\s+/g,' ').trim();if(alt.length>=2&&alt.length<=220)tx=alt;else tx=''}
if(/^(featured image|thumbnail|thumb|poster|image|photo|cover|featured)$/i.test(tx))tx='';
var cc=a.closest('article,li,.post,.item,.entry,[class*="card"],[class*="result"]');var h2=cc&&cc.querySelector('h1,h2,h3,h4,.title,.entry-title');var a2=((h2&&h2.textContent)||'').replace(/\s+/g,' ').trim();if(a2.length<2||a2.length>220)a2='';
seen[key]=1;out.push({h:key,t:tx,a:a2})}
if(out.length===0&&!ec){try{var cs=document.querySelectorAll('[role="link"],[data-href],[data-url],[onclick],[class*="card" i],[class*="result" i],[class*="poster" i]');var cn=0,sn={};
for(var ci=0;ci<cs.length&&cn<60;ci++){var c=cs[ci];if(c.closest('nav,footer,header,.menu,.navbar,#menu,#footer'))continue;
var dh=c.getAttribute('data-href')||c.getAttribute('data-url')||'';var ch2=c.querySelector('h1,h2,h3,h4,h5,[class*="title" i],[class*="name" i]');
var ct=((ch2&&ch2.textContent)||c.getAttribute('aria-label')||'').replace(/\s+/g,' ').trim();
if(ct.length<2||ct.length>160){var ci2=c.querySelector('img');ct=((ci2&&ci2.alt)||'').replace(/\s+/g,' ').trim()}
if(ct.length<2||ct.length>160||/no results|0 results|results for|not found|try a different/i.test(ct)||sn[ct])continue;sn[ct]=1;
var hu=location.href.split('#')[0]+'#r'+cn;if(dh){try{hu=new URL(dh,location.href).href}catch(e){}}
out.push({h:hu,t:ct,a:''});cn++}}catch(e){}}
return JSON.stringify({ch:ch,done:done,busy:busy,ec:ec,u:location.href,links:out})}catch(e){return JSON.stringify({ch:false,done:false,err:String(e)})}})()
"""
    }
}
