package com.onair.tv

import android.webkit.CookieManager
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL

/**
 * "Play Now" fast step for JAV websites: reads the video page (and the player page it points to) over plain
 * network and takes the real video address out of the text. No hidden browser, no button pressing.
 *
 * Works for: Missav (address packed inside the page), Kissjav (mp4 inside the page), and every website that
 * shows its video through a player page of the StreamWish / VidHide family (Sexjavhd, Javgg, Javdoe, Javhd ...).
 * When nothing is found it just returns: the old hidden-browser way keeps working as before.
 */
object DirectVideo {

    class Found(val url: String, val kind: String, val ref: String)

    private const val MAX_BODY = 900_000
    private const val BUDGET_MS = 25_000L
    private const val MAX_PAGES = 8

    /** Only JAV style websites are handled here. */
    fun supports(pageUrl: String): Boolean {
        val h = try { URI(pageUrl).host?.lowercase() ?: "" } catch (_: Throwable) { "" }
        // tracker / advert websites often have "jav" in their name (t.javhd-trk.com): never handled here
        if (Regex("(?i)trk|track|trckr|click|adserv|\\bads?\\b|pop|smart").containsMatchIn(h)) return false
        if (TubeDirect.supports(pageUrl)) return true
        // Streamtape / Dood family video servers (Aagmaal's other servers): the real mp4 address is read from their page
        if (isStreamtape(h) || isDood(h)) return true
        // Indian adult web series websites: the real video sits in a player page (iframe) of the episode page, read the same way
        if (holdsAds(pageUrl)) return true
        return h.contains("jav") || h.contains("missav") || h.contains("fc2") || h.contains("supjav")
    }

    /**
     * Aagmaal / IsitMaal: the episode page itself plays advert videos (and opens pop-ups) before the real video,
     * so the page videos wait while the player page of the episode is read (like the big video websites).
     */
    fun holdsAds(pageUrl: String): Boolean {
        val h = try { URI(pageUrl).host?.lowercase() ?: "" } catch (_: Throwable) { "" }
        return h.contains("aagmaal") || h.contains("isitmaal")
    }

    /**
     * Blocking: call it from a background thread. [onFound] is called for every video address found,
     * [trace] gets short notes for the Play Now report. Returns how many addresses were found.
     */
    fun run(
        pageUrl: String,
        ua: String,
        alive: () -> Boolean,
        trace: (String) -> Unit,
        onFound: (Found) -> Unit,
        firstBody: String? = null,     // the page text taken from the hidden browser itself (it already passed the Cloudflare check)
        onGone: () -> Unit = {}        // Streamtape / Dood: the server says the file is deleted -> this server is dropped at once
    ): Int {
        val t0 = System.currentTimeMillis()
        val seenPages = HashSet<String>()
        val emitted = HashSet<String>()
        var pages = 0
        var count = 0
        var sTraced = false

        // queue of (page address, the page that pointed to it, depth)
        class Q(val url: String, val ref: String, val depth: Int)
        val queue = ArrayList<Q>()
        queue.add(Q(doodPage(pageUrl), "", 0))

        while (queue.isNotEmpty() && alive() && pages < MAX_PAGES && System.currentTimeMillis() - t0 < BUDGET_MS) {
            val q = queue.removeAt(0)
            if (!seenPages.add(q.url)) continue
            val body0 = if (q.depth == 0 && firstBody != null && !isDood(hostOf(q.url))) firstBody else try { httpGet(q.url, q.ref, ua) } catch (_: Throwable) { null }
            // HQporner: an unreadable / "not found" page is retried on its other host names inside TubeDirect
            val body = if (body0 == null && q.depth == 0 && hostOf(q.url).contains("hqporner")) "" else body0
            pages++
            if (body == null) {
                val cd = codes[q.url] ?: 0
                trace("direct: page not readable " + hostOf(q.url) + (if (cd > 0) " (HTTP " + cd + ")" else ""))
                if (q.depth == 0 && (cd == 404 || cd == 410) && (isStreamtape(hostOf(q.url)) || isDood(hostOf(q.url)))) {
                    trace("direct: this server says the video is deleted")
                    onGone()
                    break
                }
                continue
            }
            if (q.depth == 0 && (isStreamtape(hostOf(q.url)) || isDood(hostOf(q.url))) && isGonePage(body)) {
                trace("direct: this server says the video is deleted")
                onGone()
                break
            }
            val text = expand(body)
            // Streamtape / Dood family: one plain mp4 address (the phone asks for it itself, so it matches the phone's IP)
            if (q.depth == 0) {
                val hh = hostOf(q.url)
                val sv = try { if (isStreamtape(hh)) streamtapeIn(text, q.url) else if (isDood(hh)) doodVideo(q.url, text, ua, trace) else null } catch (_: Throwable) { null }
                if (sv == null && isStreamtape(hh)) trace("direct: streamtape: no video address in the page (" + text.length + " chars)")
                if (sv != null) {
                    count++
                    trace("direct: video from " + hh)
                    onFound(Found(sv, "video", q.url))
                    break
                }
            }
            // big adult video websites: the address is read by the website's own known layout; nothing else is guessed from the page
            if (q.depth == 0 && TubeDirect.supports(q.url)) {
                val tv = try { TubeDirect.extract(q.url, text, ua) } catch (_: Throwable) { emptyList() }
                for (v in tv) {
                    if (!emitted.add(v.first)) continue
                    count++
                    trace("direct: " + v.second + " from " + hostOf(q.url))
                    onFound(Found(v.first, v.second, TubeDirect.refFor(v.first, q.url)))
                }
                if (tv.isNotEmpty() && (hostOf(q.url).contains("pissvids") || hostOf(q.url).contains("analvids"))) trace("direct: av qualities " + tv.joinToString(",") { TubeDirect.qualityOf(it.first).toString() + "p" } + " | " + tv.first().first.substringBefore('?').takeLast(70))
                if (tv.isEmpty()) trace("direct: no video address in this " + hostOf(q.url) + " page")
                break
            }
            val here = videosIn(text, q.depth > 0, q.url)
            for (v in here) {
                if (!emitted.add(v.first)) continue
                count++
                trace("direct: " + v.second + " from " + hostOf(q.url))
                onFound(Found(v.first, v.second, q.url))
            }
            // jav.guru player page gave nothing: write a short look at it in the report (once), so the next fix can use it
            if (here.isEmpty() && q.depth > 0 && !sTraced && q.url.contains("searcho")) {
                sTraced = true
                val t = text.replace(Regex("\\s+"), " ")
                trace("searcho: " + t.length + " chars")
                Regex("https?:[^\"' <>]{8,110}").findAll(t).map { it.value }.filter { !BAD_HOST.containsMatchIn(it) }.distinct().take(4).forEach { trace("searcho url: $it") }
                val sc = Regex("(?is)<script(?![^>]*\\bsrc=)[^>]*>(.*?)</script>").findAll(t).map { it.groupValues[1].trim() }.filter { it.length > 20 }.maxByOrNull { it.length }
                if (sc != null) { var i = 0; while (i < sc.length && i < 600) { trace("searcho js: " + sc.substring(i, minOf(i + 150, sc.length))); i += 150 } }
            }
            // a player page was read and gave a video: that is enough
            if (here.isNotEmpty() && q.depth > 0) break
            if (here.isNotEmpty() && q.depth == 0) break
            // otherwise follow the player pages this page points to
            if (q.depth < 2) {
                for (e in embedsIn(text, q.url)) {
                    if (!seenPages.contains(e) && queue.none { it.url == e }) queue.add(Q(e, q.url, q.depth + 1))
                }
            }
        }
        if (count == 0) trace("direct: nothing found (" + pages + " pages)")
        return count
    }

    // ------------------------------------------------------------------ reading text

    /** One page / data text over the network (null when it cannot be read). Blocking. */
    fun fetch(url: String, ref: String, ua: String): String? = try { httpGet(url, ref, ua) } catch (_: Throwable) { null }

    private val altsMap = java.util.concurrent.ConcurrentHashMap<String, String>()

    /** JSON list [{"h":1080,"u":"..."}, ...] (best first) of the qualities of a video played by [bestVariant]; "" when none. */
    fun altsJson(url: String): String = altsMap[url] ?: ""

    /**
     * A quality list (master playlist) with 2 or more different sizes -> the address of the best one (1080p, then 720p ...),
     * and the whole list is remembered for the Quality menu. null = leave the address as it is (one quality only, sound kept
     * in a separate list, or not a quality list). Blocking.
     */
    fun bestVariant(url: String, ref: String, ua: String): String? {
        val txt = fetch(url, ref, ua) ?: return null
        if (!txt.contains("#EXT-X-STREAM-INF")) return null
        if (Regex("(?i)#EXT-X-MEDIA:[^\\n]*TYPE=AUDIO[^\\n]*URI=").containsMatchIn(txt)) return null
        // subtitle tracks, or two or more audio languages: play the whole list so no language / subtitle is lost
        if (Regex("(?i)#EXT-X-MEDIA:[^\\n]*TYPE=SUBTITLES").containsMatchIn(txt)) return null
        if (Regex("(?i)#EXT-X-MEDIA:[^\\n]*TYPE=AUDIO").findAll(txt).count() >= 2) return null
        val vars = ArrayList<Pair<Int, String>>()
        var hh = 0
        var pending = false
        for (raw in txt.lineSequence()) {
            val l = raw.trim()
            if (l.startsWith("#EXT-X-STREAM-INF:")) {
                val m = Regex("RESOLUTION=(\\d+)x(\\d+)").find(l)
                hh = if (m != null) minOf(m.groupValues[1].toIntOrNull() ?: 0, m.groupValues[2].toIntOrNull() ?: 0) else 0
                pending = true
            } else if (pending && l.isNotEmpty() && !l.startsWith("#")) {
                pending = false
                val abs = try { URI(url).resolve(l).toString() } catch (_: Throwable) { continue }
                vars.add(Pair(hh, abs))
            }
        }
        val best = vars.filter { it.first > 0 }.sortedByDescending { it.first }.distinctBy { it.first }
        if (best.size < 2) return null
        val arr = org.json.JSONArray()
        for (x in best) arr.put(org.json.JSONObject().put("h", x.first).put("u", x.second))
        if (altsMap.size > 100) altsMap.clear()
        val js = arr.toString()
        for (x in best) altsMap[x.second] = js
        return best[0].second
    }

    /** HTTP status of the last page read that did not answer 200 (key = the address asked for). */
    private val codes = java.util.concurrent.ConcurrentHashMap<String, Int>()

    private fun httpGet(url0: String, ref: String, ua: String): String? {
        var url = url0
        for (hop in 0 until 5) {
            val c = URL(url).openConnection() as HttpURLConnection
            try {
                c.instanceFollowRedirects = false
                c.connectTimeout = 6_000
                c.readTimeout = 8_000
                c.setRequestProperty("User-Agent", ua)
                c.setRequestProperty("Accept", "text/html,application/xhtml+xml,*/*;q=0.8")
                c.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                // PornPics "load more" pages (?limit=20&offset=N) answer a list of galleries to an ajax-style request
                if (url.contains("offset=") && (URL(url).host.endsWith("pornpics.com"))) {
                    c.setRequestProperty("Accept", "application/json, text/javascript, */*; q=0.01")
                    c.setRequestProperty("X-Requested-With", "XMLHttpRequest")
                }
                if (ref.startsWith("http")) c.setRequestProperty("Referer", ref)
                try {
                    val ck = listOf(CookieManager.getInstance().getCookie(url), TubeDirect.cookieFor(url)).filter { !it.isNullOrEmpty() }.joinToString("; ")
                    if (ck.isNotEmpty()) c.setRequestProperty("Cookie", ck)
                } catch (_: Throwable) {}
                val code = c.responseCode
                if (code in 301..308 && code != 304) {
                    val loc = c.getHeaderField("Location") ?: return null
                    url = URI(url).resolve(loc).toString()
                    if (!(url.startsWith("http://") || url.startsWith("https://"))) return null
                    continue
                }
                // FullPorn answers 404 for a removed (DMCA) video but the page still holds its Download link: that page is read too
                val goneOk = (code == 404 || code == 410) && url.contains("fullporn.")
                if (code != 200 && !goneOk) { if (codes.size > 200) codes.clear(); codes[url0] = code; return null }
                val ct = c.contentType ?: ""
                val cs = Regex("(?i)charset=([\\w-]+)").find(ct)?.groupValues?.get(1) ?: "UTF-8"
                val out = ByteArrayOutputStream()
                (if (goneOk) c.errorStream else c.inputStream)?.use { ins ->
                    val buf = ByteArray(16 * 1024)
                    while (out.size() < MAX_BODY) {
                        val n = ins.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                    }
                }
                return try { String(out.toByteArray(), charset(cs)) } catch (_: Throwable) { String(out.toByteArray(), Charsets.UTF_8) }
            } catch (_: Throwable) {
                return null
            } finally {
                try { c.disconnect() } catch (_: Throwable) {}
            }
        }
        return null
    }

    // ------------------------------------------------------------------ packed script ("eval(function(p,a,c,k,e,d)...")

    private val PACK_RE = Regex(
        "\\}\\('((?:[^'\\\\]|\\\\.)*)',\\s*(\\d+)\\s*,\\s*(\\d+)\\s*,\\s*'((?:[^'\\\\]|\\\\.)*)'\\.split\\('\\|'\\)",
        RegexOption.DOT_MATCHES_ALL
    )
    private val WORD_RE = Regex("\\b\\w+\\b")

    /** The page text, plus every packed script of it written out in plain text (and "\/" turned into "/"). */
    private fun expand(body: String): String {
        val sb = StringBuilder(body.length + 4096)
        sb.append(body)
        try {
            var n = 0
            for (m in PACK_RE.findAll(body)) {
                if (n++ >= 6) break
                val u = unpack(m.groupValues[1], m.groupValues[2].toInt(), m.groupValues[3].toInt(), m.groupValues[4])
                if (u.isNotEmpty()) sb.append('\n').append(u)
            }
        } catch (_: Throwable) {}
        return sb.toString().replace("\\/", "/").replace("&amp;", "&")
    }

    private fun unpack(payload: String, base: Int, count: Int, dict: String): String {
        if (base < 2 || base > 62 || count <= 0) return ""
        val keys = dict.split('|')
        val p = payload.replace("\\'", "'").replace("\\\\", "\\")
        return WORD_RE.replace(p) { mr ->
            val w = mr.value
            val idx = parseBase(w, base)
            if (idx >= 0 && idx < keys.size && keys[idx].isNotEmpty()) keys[idx] else w
        }
    }

    /** 0-9 a-z A-Z digits (a = 10 ... z = 35, A = 36 ...). -1 when the word is not a number of this base. */
    private fun parseBase(w: String, base: Int): Int {
        var v = 0L
        for (ch in w) {
            val d = when (ch) {
                in '0'..'9' -> ch - '0'
                in 'a'..'z' -> ch - 'a' + 10
                in 'A'..'Z' -> ch - 'A' + 36
                else -> return -1
            }
            if (d >= base) return -1
            v = v * base + d
            if (v > 1_000_000L) return -1
        }
        return v.toInt()
    }

    // ------------------------------------------------------------------ finding videos and player pages

    private val M3U8_RE = Regex("https?://[^\\s\"'\\\\<>()]+?\\.m3u8[^\\s\"'\\\\<>()]*")
    private val TXT_RE = Regex("https?://[^\\s\"'\\\\<>()]+/master\\.txt[^\\s\"'\\\\<>()]*")
    private val REL_RE = Regex("[\"'](/[^\"'\\s\\\\<>]+?\\.(?:m3u8|txt)(?:\\?[^\"'\\s\\\\<>]*)?)[\"']")
    private val MP4_RE = Regex("https?://[^\\s\"'\\\\<>()]+?\\.mp4[^\\s\"'\\\\<>()]*")
    private val BAD_VIDEO = Regex("(?i)preview|trailer|teaser|/thumb|sample|/ads?/|banner|promo")

    /** Video addresses in [text]: (address, kind). kind = m3u8m (list with qualities), m3u8, video (mp4). */
    private fun videosIn(text: String, onPlayerPage: Boolean, base: String = ""): List<Pair<String, String>> {
        val out = ArrayList<Pair<String, String>>()
        fun add(u0: String, kind: String) {
            val u = u0.trimEnd('.', ',', ';', ')', '\\')
            if (BAD_VIDEO.containsMatchIn(u)) return
            if (out.none { it.first == u }) out.add(Pair(u, kind))
        }
        for (m in M3U8_RE.findAll(text)) {
            val u = m.value
            val master = u.contains("playlist.m3u8") || u.contains("master.m3u8") || u.contains("index.m3u8")
            add(u, if (master) "m3u8m" else "m3u8")
        }
        for (m in TXT_RE.findAll(text)) add(m.value, "m3u8m")
        // some player pages write one of their addresses without the website name ("/stream/.../master.m3u8"): made complete with the player page address
        if (base.startsWith("http")) for (m in REL_RE.findAll(text)) {
            val p = m.groupValues[1]
            if (p.endsWith(".txt") && !p.contains("master")) continue
            val abs = try { URI(base).resolve(p).toString() } catch (_: Throwable) { continue }
            val master = abs.contains("playlist.m3u8") || abs.contains("master.m3u8") || abs.contains("index.m3u8") || abs.contains("master.txt")
            add(abs, if (master) "m3u8m" else "m3u8")
        }
        // a plain mp4 on a normal page is often another (related) video: only a real download address ("/get_file/") counts there
        if (out.isEmpty()) {
            val mp = ArrayList<Pair<String, Int>>()
            for (m in MP4_RE.findAll(text)) if (m.value.contains("/get_file/") || (onPlayerPage && !BAD_HOST.containsMatchIn(m.value))) {
                val n0 = out.size
                add(m.value, "video")
                if (out.size > n0) mp.add(Pair(out.last().first, TubeDirect.qFromUrl(out.last().first)))
            }
            // every quality of the video: best first, and all of them go to the Quality menu
            if (mp.size > 1) {
                val order = mp.sortedByDescending { it.second }.map { it.first }
                out.sortBy { order.indexOf(it.first) }
                TubeDirect.registerQualities(mp)
            }
        }
        // the best first: lists with qualities, then plain playlists, then files; "hls2" style addresses (m3u8) before ".txt" ones
        out.sortBy { when {
            it.second == "m3u8m" && it.first.contains(".m3u8") -> 0
            it.second == "m3u8m" -> 1
            it.second == "m3u8" -> 2
            else -> 3
        } }
        val cap = if (out.isNotEmpty() && out.all { it.second == "video" }) 8 else 4
        return if (out.size > cap) ArrayList(out.subList(0, cap)) else out
    }

    private val IFRAME_RE = Regex("(?is)<iframe\\b[^>]*?\\b(?:data-lazy-src|data-src|src)\\s*=\\s*[\"']([^\"']+)[\"']")
    private val IFRAME_TAG_RE = Regex("(?is)<iframe\\b[^>]*>")
    private val SIZE_W = Regex("(?i)\\bwidth\\s*[=:]\\s*[\"']?(\\d{1,4})(?!\\d|%)(?:px)?")
    private val SIZE_H = Regex("(?i)\\bheight\\s*[=:]\\s*[\"']?(\\d{1,4})(?!\\d|%)(?:px)?")
    private val PLAYER_PATH = Regex("(?i)/(e|v|vv|embed|embed-[^/]*|player|stream|play|f|watch)/|supjav\\.php|searcho|\\bembed|findjav\\.|sexjavhd\\.|sadie-shop\\.|missav\\.guide|mostplayer\\.")
    private val DATA_EMBED_RE = Regex("(?i)\\b(?:data-embed|data-link|data-url)\\s*=\\s*[\"']([A-Za-z0-9+/=_-]{16,})[\"']")
    private val IFRAME_B64_RE = Regex("(?i)iframe_url\"\\s*:\\s*\"([A-Za-z0-9+/=]{16,})\"")
    private val JS_FRAME_RE = Regex("(?i)(?:embed_?url|embedUrl|iframe_?src)\\s*[:=]\\s*[\"'](https?://[^\"']+)[\"']")
    private val BAD_HOST = Regex("(?i)googletagmanager|doubleclick|google-analytics|googlesyndication|creative\\.|smartpop|snaptrckr|myavlive|mayzaent|whitetrafsa|histats|magsrv|exoclick|juicyads|trafficjunky|banner|youtube|facebook|twitter|disqus|recaptcha|turnstile|cloudflare\\.com/cdn-cgi|trailerhg|/api/spots|subid|\\.ads?\\.|adserver")

    /** Player pages that a page points to (iframes, base64 addresses). Ad frames are left out. */
    private fun embedsIn(text: String, base: String): List<String> {
        val raw = ArrayList<String>()
        for (m in IFRAME_TAG_RE.findAll(text)) {
            val tag = m.value
            val src = IFRAME_RE.find(tag)?.groupValues?.get(1) ?: continue
            // advert banners are small frames (300x250, 300x100, 728x90 ...): a real player is big or sized in %
            val w = SIZE_W.find(tag)?.groupValues?.get(1)?.toIntOrNull() ?: 0
            val h = SIZE_H.find(tag)?.groupValues?.get(1)?.toIntOrNull() ?: 0
            if ((w in 1..480) || (h in 1..260)) continue
            raw.add(src)
        }
        for (m in JS_FRAME_RE.findAll(text)) raw.add(m.groupValues[1])
        for (m in DATA_EMBED_RE.findAll(text)) decode64(m.groupValues[1])?.let { raw.add(it) }
        for (m in IFRAME_B64_RE.findAll(text)) decode64(m.groupValues[1])?.let { raw.add(it) }
        val out = ArrayList<String>()
        for (r0 in raw) {
            val r = r0.replace("&amp;", "&").trim()
            if (r.isEmpty() || r.startsWith("about:") || r.startsWith("javascript:") || r.startsWith("data:")) continue
            val abs = try { URI(base).resolve(r.replace(" ", "%20")).toString() } catch (_: Throwable) { continue }
            if (!(abs.startsWith("http://") || abs.startsWith("https://"))) continue
            if (BAD_HOST.containsMatchIn(abs)) continue
            if (abs == base || out.contains(abs)) continue
            out.add(abs)
            if (out.size >= 12) break
        }
        // player-looking addresses (/e/..., /v/..., /embed/...) first, then the rest; only a few are tried
        val sorted = out.sortedBy { if (PLAYER_PATH.containsMatchIn(it)) 0 else 1 }
        return if (sorted.size > 8) sorted.subList(0, 8) else sorted
    }

    /** Base64 text that holds a web address -> the address, else null. */
    private fun decode64(s: String): String? {
        return try {
            val t = s.replace('-', '+').replace('_', '/')
            val d = String(Base64.decode(t, Base64.DEFAULT), Charsets.UTF_8).trim()
            if (d.startsWith("http://") || d.startsWith("https://")) d else null
        } catch (_: Throwable) { null }
    }

    // ------------------------------------------------------------------ Streamtape / Dood family

    private fun isStreamtape(h: String) = Regex("(?i)tpead|streamtape|strtape|tapecontent|shavetape").containsMatchIn(h)
    private fun isDood(h: String) = Regex("(?i)playmogo|dood").containsMatchIn(h)

    /** Dood's download page (/d/ID) holds no video data: its player page (/e/ID) is read instead. */
    private fun doodPage(u: String): String =
        if (isDood(hostOf(u))) u.replaceFirst(Regex("^(https?://[^/]+)/d/"), "$1/e/") else u

    private val ST_RE = Regex("""'(//[^'\s]+?/get_)'\s*\+\s*\('([^']+)'\)((?:\.substring\(\d+\))+)""")
    private val SUB_RE = Regex("""substring\((\d+)\)""")

    /** Streamtape: the page script writes the address as '//host/get_' + ('xxxvideo?id=...').substring(a).substring(b). Other copies of it in the page are decoys with a wrong token. */
    private fun streamtapeIn(text: String, page: String): String? {
        for (m in ST_RE.findAll(text)) {
            var t = m.groupValues[2]
            var ok = true
            for (n in SUB_RE.findAll(m.groupValues[3])) {
                val k = n.groupValues[1].toInt()
                if (k > t.length) { ok = false; break }
                t = t.substring(k)
            }
            if (!ok || !t.startsWith("video?id=")) continue
            val u = URI(page)
            return u.scheme + "://" + u.host + "/get_" + t + "&stream=1"
        }
        // the page may write the same address a little differently: read the page's own assignment (only text pieces and .substring are understood)
        for (m in ST_ASSIGN_RE.findAll(text).toList().asReversed()) {
            val r = try { StrEval(m.groupValues[1]).run() } catch (_: Throwable) { null } ?: continue
            if (r.startsWith("//") && r.contains("get_video?id=") && r.contains("token=")) {
                val u = URI(page)
                return u.scheme + ":" + r + (if (r.contains("stream=1")) "" else "&stream=1")
            }
        }
        return null
    }

    private val ST_ASSIGN_RE = Regex("""getElementById\(\s*['"](?:robotlink|ideoooolink|norobotlink|videolink)['"]\s*\)\s*\.innerHTML\s*=\s*([^;]+);""")
    private val SUB_CALL_RE = Regex("""\.(substring|slice|substr)\(\s*(\d+)\s*(?:,\s*(\d+)\s*)?\)""")

    /** Reads  'text' + ('text').substring(n)  style expressions. Nothing else is understood and nothing is executed. */
    private class StrEval(val src: String) {
        var i = 0
        fun run(): String? { val v = expr() ?: return null; ws(); return if (i == src.length) v else null }
        fun ws() { while (i < src.length && src[i].isWhitespace()) i++ }
        fun expr(): String? {
            var v = term() ?: return null
            while (true) {
                ws()
                if (i < src.length && src[i] == '+') { i++; v += (term() ?: return null) } else break
            }
            return v
        }
        fun term(): String? {
            ws()
            var v: String
            if (i < src.length && (src[i] == '\'' || src[i] == '"')) {
                val q = src[i++]
                val sb = StringBuilder()
                while (i < src.length && src[i] != q) {
                    if (src[i] == '\\' && i + 1 < src.length) i++
                    sb.append(src[i]); i++
                }
                if (i >= src.length) return null
                i++
                v = sb.toString()
            } else if (i < src.length && src[i] == '(') {
                i++
                v = expr() ?: return null
                ws()
                if (i >= src.length || src[i] != ')') return null
                i++
            } else return null
            while (true) {
                ws()
                if (i < src.length && src[i] == '.') {
                    val m = SUB_CALL_RE.find(src, i)
                    if (m == null || m.range.first != i) return null
                    val a = m.groupValues[2].toInt()
                    val b = m.groupValues[3]
                    if (a > v.length) return null
                    v = when (m.groupValues[1]) {
                        "substr" -> if (b.isEmpty()) v.substring(a) else v.substring(a, minOf(v.length, a + b.toInt()))
                        else -> if (b.isEmpty()) v.substring(a) else v.substring(a, minOf(v.length, maxOf(a, b.toInt())))
                    }
                    i = m.range.last + 1
                } else break
            }
            return v
        }
    }

    private val PASS_RE = Regex("""/pass_md5/[A-Za-z0-9_\-/]+""")

    /** Dood family: the player page names a /pass_md5/ address; it answers with the start of the mp4 address, which is finished with a token. */
    private fun doodVideo(page: String, text: String, ua: String, trace: (String) -> Unit = {}): String? {
        val path = PASS_RE.find(text)?.value
        if (path == null) { trace("direct: dood: no /pass_md5/ in the player page (" + text.length + " chars)"); return null }
        val token = path.substringAfterLast('/')
        val u = URI(page)
        val pu = u.scheme + "://" + u.host + path
        val base = httpGet(pu, page, ua)?.trim()
        if (base == null) { trace("direct: dood: pass_md5 not readable (HTTP " + (codes[pu] ?: 0) + ")"); return null }
        if (!base.startsWith("http")) { trace("direct: dood: pass_md5 gave no address (" + base.take(24) + ")"); return null }
        val chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        val rnd = (1..10).map { chars.random() }.joinToString("")
        return base + rnd + "?token=" + token + "&expiry=" + System.currentTimeMillis()
    }

    private fun hostOf(u: String): String = try { URI(u).host ?: u } catch (_: Throwable) { u }

    /** Streamtape / Dood "deleted" page: a short page whose text says the video is gone. */
    private val GONE_RE = Regex("(?i)video not found|maybe it got deleted|file (was )?(deleted|removed|not found)|this (video|file) (has been|was) (deleted|removed)")
    private fun isGonePage(body: String): Boolean {
        if (body.length > 60_000 || body.contains("get_video") || body.contains("/pass_md5/")) return false
        return GONE_RE.containsMatchIn(body)
    }

    /** Dood family host (Playmogo ...): its video address can also be built inside the hidden browser. */
    fun isDoodHost(h: String): Boolean = isDood(h)
}
