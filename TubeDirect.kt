package com.onair.tv

import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.math.BigInteger
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.util.concurrent.ConcurrentHashMap

/**
 * "Play Now" fast step for the big adult video websites: the real video address is taken out of the video page
 * itself (or out of the small data request the page makes), so no hidden browser and no button pressing is needed.
 *
 * Handled: Xvideos, Xnxx, Pornhub, Eporner, Porntrex (and other KVS sites with plain addresses), Noodlemagazine, Sxyprn.
 *
 * Every function only reads text and returns addresses (best first). When the page has changed and nothing
 * is found, it returns an empty list and the normal hidden-browser way keeps working as the backup.
 */
object TubeDirect {

    private val NAMES = listOf("xvideos", "xnxx", "pornhub", "eporner", "porntrex", "noodlemagazine", "sxyprn", "xhamster", "hqporner", "fullporn", "trexporn", "pissvids", "analvids", "kissjav", "upload18", "rule34video", "hentaihaven")

    fun supports(pageUrl: String): Boolean {
        val h = hostOf(pageUrl)
        return NAMES.any { h.contains(it) }
    }

    /** Extra cookies that skip the "I am 18" page of a website (added to the plain network request). */
    fun cookieFor(url: String): String {
        val h = hostOf(url)
        return when {
            h.contains("pornhub") -> "age_verified=1; accessAgeDisclaimerPH=1; accessPH=1; platform=pc"
            h.contains("xvideos") || h.contains("xnxx") -> "html5=1"
            else -> ""
        }
    }

    /**
     * [html] = the video page text (already unescaped). Blocking (may do one small network request).
     * Returns (address, kind) best first. kind = m3u8m (list with qualities), m3u8, video (mp4).
     */
    fun extract(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val h = hostOf(pageUrl)
        val out = when {
            h.contains("xvideos") || h.contains("xnxx") -> xvideos(html)
            h.contains("pornhub") -> pornhub(pageUrl, html, ua)
            h.contains("eporner") -> eporner(pageUrl, html, ua)
            h.contains("noodlemagazine") -> noodle(html)
            h.contains("porntrex") || h.contains("kissjav") || h.contains("rule34video") -> kvs(pageUrl, html, ua).ifEmpty { htmlSources(html) }
            h.contains("xhamster") -> xhamster(pageUrl, html, ua)
            h.contains("hqporner") -> hqporner(pageUrl, html, ua)
            h.contains("upload18") || h.contains("fullporn") || h.contains("trexporn") || h.contains("pissvids") || h.contains("analvids") -> siteSources(pageUrl, html, ua)
            h.contains("sxyprn") -> sxyprn(pageUrl, html)
            h.contains("hentaihaven") -> hentaiHaven(pageUrl, html, ua)
            else -> emptyList()
        }
        val res = out.filter { it.first.startsWith("http") }.distinctBy { it.first }
        register(res)
        return res
    }

    // ------------------------------------------------------------------ HentaiHaven

    /**
     * The player tag carries the real playlist: data-player-source="https://octopusmanifest.org/<id>/playlist_vp9.m3u8".
     * The same folder also holds playlist.m3u8 (plain H.264, plays on every phone); it goes first when it answers.
     * (The .mp4 files seen on the page are only small hover previews and advert clips.)
     */
    private fun hentaiHaven(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val re = Regex("data-player-source\\s*=\\s*[\"']([^\"']+)[\"']")
        fun find(x: String): String? = re.find(x.replace("\\/", "/").replace("&amp;", "&"))?.groupValues?.get(1)?.trim()
        var src = find(html)
        // the browser text may be taken too early: the page is also read once over the network
        if (src == null) src = try { DirectVideo.fetch(pageUrl, "", ua)?.let { find(it) } } catch (_: Throwable) { null }
        if (src == null || !src.startsWith("http")) return emptyList()
        val list = ArrayList<String>()
        if (src.contains("_vp9.m3u8")) list.add(src.replace("_vp9.m3u8", ".m3u8"))
        list.add(src)
        val ok = list.filter { try { playlistOk(it, pageUrl, ua) } catch (_: Throwable) { false } }
        return (if (ok.isEmpty()) list else ok).map { Pair(it, "m3u8m") }
    }

    /**
     * HentaiHaven result cards open the series page (/watch/<name>/), and that page has no player: the player is on the
     * episode page. Returns the address of the episode page to open (the wanted episode, else the first one);
     * null when this is not such a series page.
     */
    fun hhEpisodeUrl(pageUrl: String, html: String, want: Int): String? {
        if (!hostOf(pageUrl).contains("hentaihaven")) return null
        val uri = try { URI(pageUrl) } catch (_: Throwable) { return null }
        val m = Regex("^/watch/([^/]+)/?$").find(uri.path ?: "") ?: return null
        if (html.contains("data-player-source")) return null      // the player is already on this page
        val slug = m.groupValues[1]
        val nums = Regex("/watch/" + Regex.escape(slug) + "/episode-(\\d+)").findAll(html).mapNotNull { it.groupValues[1].toIntOrNull() }.toSortedSet()
        val ep = if (want > 0 && nums.contains(want)) want else (nums.firstOrNull() ?: 1)
        return uri.scheme + "://" + uri.host + "/watch/" + slug + "/episode-" + ep + "/"
    }

    // ------------------------------------------------------------------ every quality of one video

    /** The real quality (height) of every single-quality address that was found. */
    private val qOf = ConcurrentHashMap<String, Int>()
    private val altsOf = ConcurrentHashMap<String, String>()

    private fun mark(url: String, q: Int) {
        if (q in 100..4400) {
            if (qOf.size > 600) qOf.clear()
            qOf[url] = q
        }
    }

    /** JSON list [{"h":1080,"u":"..."}, ...] (best first) of all qualities found for the video that starts with [url]; "" when there is only one. */
    fun altsJson(url: String): String = altsOf[url] ?: ""

    private fun register(list: List<Pair<String, String>>) {
        val l = list.mapNotNull { p -> qOf[p.first]?.let { Pair(it, p.first) } }
            .sortedByDescending { it.first }.distinctBy { it.first }
        if (l.size < 2) return
        val arr = JSONArray()
        for (x in l) arr.put(JSONObject().put("h", x.first).put("u", x.second))
        val txt = arr.toString()
        if (altsOf.size > 100) altsOf.clear()
        for (p in list) altsOf[p.first] = txt
    }

    /** A file address answers a tiny ranged request (200 / 206). */
    private fun reachable(url: String, ref: String, ua: String): Boolean = try {
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 5_000
        c.readTimeout = 6_000
        c.setRequestProperty("User-Agent", ua)
        if (ref.startsWith("http")) c.setRequestProperty("Referer", ref)
        c.setRequestProperty("Range", "bytes=0-1")
        val code = c.responseCode
        try { c.disconnect() } catch (_: Throwable) {}
        code == 200 || code == 206
    } catch (_: Throwable) { false }

    /** A playlist address really gives a playlist. */
    private fun playlistOk(url: String, ref: String, ua: String): Boolean =
        (DirectVideo.fetch(url, ref, ua) ?: "").contains("#EXTM3U")

    // ------------------------------------------------------------------ Xvideos / Xnxx

    /** html5player.setVideoHLS('...') / setVideoUrlHigh('...') / setVideoUrlLow('...') */
    private fun xvideos(html: String): List<Pair<String, String>> {
        fun grab(name: String): String? =
            Regex("setVideo$name\\(\\s*['\"]([^'\"]+)['\"]\\s*\\)").find(html)?.groupValues?.get(1)
        val out = ArrayList<Pair<String, String>>()
        grab("HLS")?.let { out.add(Pair(it, "m3u8m")) }          // all qualities, the player picks
        grab("UrlHigh")?.let { out.add(Pair(it, "video")) }
        grab("UrlLow")?.let { out.add(Pair(it, "video")) }
        return out
    }

    // ------------------------------------------------------------------ Pornhub

    /** flashvars_xxx = {... "mediaDefinitions":[{"format":"hls","videoUrl":"...","quality":"720"}, ...]} */
    private fun pornhub(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val k = html.indexOf("\"mediaDefinitions\"")
        if (k < 0) return emptyList()
        val b = html.indexOf('[', k)
        if (b < 0) return emptyList()
        val arr = try { JSONArray(balanced(html, b) ?: return emptyList()) } catch (_: Throwable) { return emptyList() }
        class V(val url: String, val q: Int)
        val hls = ArrayList<V>()
        var media: String? = null
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val u = o.optString("videoUrl")
            if (u.isEmpty()) continue
            val abs = absolute(pageUrl, u)
            val q = o.optString("quality").toIntOrNull()
                ?: Regex("(\\d{3,4})P_").find(abs)?.groupValues?.get(1)?.toIntOrNull() ?: 0
            if (o.optString("format") == "hls" || abs.contains(".m3u8")) hls.add(V(abs, q))
            else if (abs.contains("get_media")) media = abs
        }
        val all = ArrayList<Triple<String, Int, String>>()   // address, quality, kind
        hls.forEach { all.add(Triple(it.url, it.q, "m3u8")) }
        // the page also gives a small list of mp4 files (one more request): only qualities the playlists do not have are added
        if (media != null && hls.none { it.q >= 1080 }) {
            val txt = DirectVideo.fetch(media, pageUrl, ua)
            val l = try { JSONArray(txt ?: "") } catch (_: Throwable) { null }
            if (l != null) {
                for (i in 0 until l.length()) {
                    val o = l.optJSONObject(i) ?: continue
                    val u = o.optString("videoUrl")
                    if (u.isEmpty()) continue
                    val q = o.optString("quality").toIntOrNull() ?: 0
                    if (q > 0 && all.none { it.second == q }) all.add(Triple(absolute(pageUrl, u), q, "video"))
                    else if (hls.isEmpty()) all.add(Triple(absolute(pageUrl, u), q, "video"))
                }
            }
        }
        val out = ArrayList<Pair<String, String>>()
        all.sortedByDescending { it.second }.forEach { mark(it.first, it.second); out.add(Pair(it.first, it.third)) }
        return out
    }

    // ------------------------------------------------------------------ Eporner

    /** The page holds a 32-letter hash; the site's own player turns it into a code and asks /xhr/video/<id> for the files. */
    private fun eporner(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val id = Regex("(?:\\bvid|video_?id)\\s*[:=]\\s*[\"']([A-Za-z0-9]{6,})[\"']").find(html)?.groupValues?.get(1)
            ?: Regex("/(?:video-|hd-porn/|embed/)([A-Za-z0-9]{6,})").find(pageUrl)?.groupValues?.get(1)
            ?: return emptyList()
        val hash = Regex("hash\\s*[:=]\\s*[\"']([0-9a-f]{32})[\"']").find(html)?.groupValues?.get(1) ?: return emptyList()
        val code = StringBuilder()
        for (i in 0 until 32 step 8) code.append(java.lang.Long.parseLong(hash.substring(i, i + 8), 16).toString(36))
        val host = hostOf(pageUrl)
        val api = "https://$host/xhr/video/$id?hash=$code&device=generic&domain=$host&fallback=false&embed=false"
        val txt = DirectVideo.fetch(api, pageUrl, ua) ?: return emptyList()
        val src = try { JSONObject(txt).optJSONObject("sources") } catch (_: Throwable) { null } ?: return emptyList()
        class V(val url: String, val q: Int, val hls: Boolean)
        val all = ArrayList<V>()
        val keys = src.keys()
        while (keys.hasNext()) {
            val kind = keys.next()
            val grp = src.optJSONObject(kind) ?: continue
            val ls = grp.keys()
            while (ls.hasNext()) {
                val label = ls.next()
                val u = grp.optJSONObject(label)?.optString("src").orEmpty()
                if (u.isEmpty() || u.contains(".mpd")) continue
                val q = Regex("(\\d{3,4})p").find(label)?.groupValues?.get(1)?.toIntOrNull() ?: 0
                all.add(V(absolute(pageUrl, u), q, kind.contains("hls", true) || u.contains(".m3u8")))
            }
        }
        val out = ArrayList<Pair<String, String>>()
        all.filter { !it.hls }.sortedByDescending { it.q }.forEach { mark(it.url, it.q); out.add(Pair(it.url, "video")) }
        all.filter { it.hls }.forEach { out.add(Pair(it.url, "m3u8m")) }
        return out
    }

    // ------------------------------------------------------------------ Noodlemagazine

    /** window.playlist = {"sources":[{"file":"...","label":"720","type":"mp4"}, ...]} */
    private fun noodle(html: String): List<Pair<String, String>> {
        val k = Regex("window\\.playlist\\s*=\\s*").find(html) ?: return emptyList()
        val b = html.indexOf('{', k.range.last)
        if (b < 0) return emptyList()
        val o = try { JSONObject(balanced(html, b) ?: return emptyList()) } catch (_: Throwable) { return emptyList() }
        val a = o.optJSONArray("sources") ?: return emptyList()
        class V(val url: String, val q: Int)
        val l = ArrayList<V>()
        for (i in 0 until a.length()) {
            val s = a.optJSONObject(i) ?: continue
            val u = s.optString("file")
            if (u.isNotEmpty()) l.add(V(u, s.optString("label").filter { it.isDigit() }.toIntOrNull() ?: 0))
        }
        return l.sortedByDescending { it.q }.map { mark(it.url, it.q); Pair(it.url, if (it.url.contains(".m3u8")) "m3u8m" else "video") }
    }

    private const val DESKTOP_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    /**
     * Runs after a video already plays: the page is read again (as the phone and as a desktop browser) and every better
     * quality found (plain files that answer) is added to the list of the playing video. Returns the new list as JSON, "" = nothing new. Blocking.
     */
    fun moreQualities(playing: String, page: String, ua: String): String {
        if (!page.startsWith("http") || !supports(page) || hostOf(page).contains("hqporner")) return ""
        val have = LinkedHashMap<Int, String>()
        try {
            val arr = JSONArray(altsOf[playing] ?: "[]")
            for (i in 0 until arr.length()) { val o = arr.getJSONObject(i); have[o.getInt("h")] = o.getString("u") }
        } catch (_: Throwable) {}
        if (have.isEmpty()) { val q = qOf[playing] ?: 0; if (q > 0) have[q] = playing }
        val found = java.util.Collections.synchronizedList(ArrayList<Pair<Int, String>>())
        val ths = listOf(ua, DESKTOP_UA).distinct().map { u2 ->
            Thread {
                try {
                    val raw = DirectVideo.fetch(page, "", u2) ?: return@Thread
                    for (x in extract(page, raw.replace("\\/", "/"), u2)) {
                        val q = qOf[x.first] ?: 0
                        if (x.second == "video" && q > 0 && !have.containsKey(q) && reachable(x.first, page, u2)) found.add(Pair(q, x.first))
                    }
                } catch (_: Throwable) {}
            }.also { it.start() }
        }
        for (t in ths) try { t.join(12000) } catch (_: Throwable) {}
        if (found.isEmpty()) return ""
        for (f in found.toList()) if (!have.containsKey(f.first)) have[f.first] = f.second
        val arr = JSONArray()
        for (k in have.keys.sortedDescending()) arr.put(JSONObject().put("h", k).put("u", have[k]))
        val txt = arr.toString()
        for (u in have.values) altsOf[u] = txt
        return txt
    }

    // ------------------------------------------------------------------ Sxyprn

    /**
     * The page player is  <video id="player_el" src="/cdn8/<code>/c7/.../x.vid">  (already written when the page ran its script).
     * When it is not there yet, the same address is built from  data-vnfo = {"<id>":"/cdn/c7/.../x.vid"}  exactly like the page script:
     *   a = sum of the digits of part 6, b = sum of the digits of part 7
     *   part 5 = part 5 - (a + b);   "cdn" becomes "cdn8/" + base64("a-host-b") with  + / =  written as  - _ .
     */
    private fun sxyprn(pageUrl: String, html: String): List<Pair<String, String>> {
        val host = hostOf(pageUrl)
        val base = "https://$host"
        val done = Regex("(?is)<video\\b[^>]*\\bid\\s*=\\s*[\"']player_el[\"'][^>]*?\\bsrc\\s*=\\s*[\"']([^\"']+)[\"']").find(html)?.groupValues?.get(1)
            ?: Regex("(?i)itemprop=[\"']contentUrl[\"']\\s+content=[\"'](/cdn[^\"']+)[\"']").find(html)?.groupValues?.get(1)
        if (done != null && done.contains("/cdn") && done.contains(".vid")) return listOf(Pair(absolute(base, done), "video"))
        val raw = Regex("data-vnfo\\s*=\\s*\"([^\"]+)\"").find(html)?.groupValues?.get(1) ?: return emptyList()
        val dec = raw.replace("&quot;", "\"").replace("\\", "")
        val path = Regex("\"(/cdn\\d*/[^\"]+)\"").find(dec)?.groupValues?.get(1) ?: return emptyList()
        val p = path.split('/')
        if (p.size < 8) return emptyList()
        fun digits(x: String): Int = x.filter { it.isDigit() }.sumOf { it - '0' }
        val a = digits(p[6])
        val b = digits(p[7])
        val n = p[5].toLongOrNull() ?: return emptyList()
        val code = Base64.encodeToString("$a-$host-$b".toByteArray(), Base64.NO_WRAP)
            .replace('+', '-').replace('/', '_').replace('=', '.')
        val parts = p.toMutableList()
        parts[5] = (n - (a + b)).toString()
        parts[1] = p[1] + "8/" + code
        return listOf(Pair(base + parts.joinToString("/"), "video"))
    }

    // ------------------------------------------------------------------ KVS websites (Porntrex ...)

    /** flashvars = { video_url: '...', video_url_text: '360p', video_alt_url: '...', video_alt_url_text: '720p' ... }
     *  Scrambled addresses ("function/0/...") are turned into the real ones with the page's license_code (the same way the site's own player does),
     *  and every one of them is checked with a tiny request before it is offered. */
    private fun kvs(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        class V(val url: String, val q: Int)
        val lic = Regex("license_code\\s*:\\s*['\"]([^'\"]+)['\"]").find(html)?.groupValues?.get(1) ?: ""
        val l = ArrayList<V>()
        for (m in Regex("\\b(video_url|video_url_hd|video_alt_url\\d*)\\s*:\\s*['\"]([^'\"]+)['\"]").findAll(html)) {
            val key = m.groupValues[1]
            var u = m.groupValues[2]
            val txt = Regex("\\b$key" + "_text\\s*:\\s*['\"]([^'\"]+)['\"]").find(html)?.groupValues?.get(1) ?: ""
            val q = Regex("(\\d{3,4})").find(txt)?.groupValues?.get(1)?.toIntOrNull()
                ?: if (key == "video_url") 360 else if (key == "video_url_hd") 720 else 480
            // some KVS websites (KissJav) give the address as base64 text
            if (!u.startsWith("http") && !u.startsWith("function/0/") && u.length >= 16 && Regex("^[A-Za-z0-9+/=]+$").matches(u)) {
                u = try { String(Base64.decode(u, Base64.DEFAULT), Charsets.UTF_8).trim() } catch (_: Throwable) { u }
            }
            if (u.startsWith("function/0/")) {
                u = kvsReal(u, lic) ?: continue
                if (!reachable(u, pageUrl, ua)) continue
            }
            if (!u.startsWith("http")) continue
            l.add(V(u, q))
        }
        return l.distinctBy { it.url }.sortedByDescending { it.q }.map { mark(it.url, it.q); Pair(it.url, "video") }
    }

    /** KVS "function/0/" address -> real address (the 32 letters of the 6th part are shuffled by a key made from the license code). */
    private fun kvsReal(video: String, license: String): String? {
        try {
            val cut = video.indexOf('?')
            val path = if (cut >= 0) video.substring(0, cut) else video
            val query = if (cut >= 0) video.substring(cut) else ""
            val parts = path.split('/').drop(2).toMutableList()
            if (parts.size < 6) return null
            val lic = license.replace("$", "")
            if (lic.length < 8 || !lic.all { it.isDigit() }) return null
            val values = lic.map { it - '0' }
            val mod = lic.replace('0', '1')
            val center = mod.length / 2
            val front = BigInteger(mod.substring(0, center + 1))
            val back = BigInteger(mod.substring(center))
            val keyDigits = front.subtract(back).abs().multiply(BigInteger.valueOf(4)).toString().take(center + 1)
            val token = ArrayList<Int>()
            for ((index, ch) in keyDigits.withIndex()) for (offset in 0 until 4) token.add((values[index + offset] + (ch - '0')) % 10)
            var magic = parts[5].take(32)
            for (o in magic.length - 1 downTo 0) {
                val l = (o + token.drop(o).sum()) % 32
                val sb = StringBuilder()
                for (i in magic.indices) sb.append(if (i == o) magic[l] else if (i == l) magic[o] else magic[i])
                magic = sb.toString()
            }
            parts[5] = magic + parts[5].substring(32)
            return parts.joinToString("/") + query
        } catch (_: Throwable) { return null }
    }

    // ------------------------------------------------------------------ Porntrex (.porn), Fullporn, Trexporn

    /** <source src="..mp4" label="1080p"> (or data-src / title="720p") tags with plain addresses. */
    private fun htmlSources(html: String): List<Pair<String, String>> {
        class V(val url: String, val q: Int)
        val l = ArrayList<V>()
        for (m in Regex("<source\\b[^>]*>", RegexOption.IGNORE_CASE).findAll(html)) {
            val tag = m.value
            var u = Regex("\\b(?:data-src|src)\\s*=\\s*[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1) ?: continue
            u = u.replace("&amp;", "&")
            if (u.startsWith("//")) u = "https:$u"
            if (!u.startsWith("http")) continue
            if (Regex("\\.(jpg|jpeg|png|webp|vtt|srt)(\\?|$)", RegexOption.IGNORE_CASE).containsMatchIn(u)) continue
            val q = Regex("(?:label|title|res|size)\\s*=\\s*[\"'][^\"']*?(\\d{3,4})", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1)?.toIntOrNull() ?: qFromUrl(u)
            l.add(V(u, q))
        }
        // highest quality first (4K / 2160p included), lower ones follow as backup
        return l.sortedByDescending { it.q }.map { mark(it.url, it.q); Pair(it.url, if (it.url.contains(".m3u8")) "m3u8m" else "video") }
    }

    private val BAD_FILE = Regex("(?i)preview|trailer|teaser|/thumb|sample|/ads?/|banner|promo")

    /** Quality (height) written inside a file address (".../1080p.mp4", "/720/", "_480.mp4"); 0 when it says nothing. */
    /** The real quality (height) known for a video address; 0 when unknown. */
    fun qualityOf(url: String): Int = qOf[url] ?: 0

    /** Several plain files of one video with their qualities: remembered so the Quality menu lists all of them. */
    fun registerQualities(list: List<Pair<String, Int>>) {
        for (x in list) mark(x.first, x.second)
        register(list.map { Pair(it.first, "video") })
    }

    fun qFromUrl(u: String): Int =
        Regex("(?<![0-9])(2160|1440|1080|720|576|480|360|240)p?(?![0-9])").find(u.substringBefore('?'))?.groupValues?.get(1)?.toIntOrNull() ?: 0

    /** Video files written in a script of the page: {"file":"...mp4","label":"1080p"} / {src:'...',quality:720} (any key order). */
    private fun jsonSources(pageUrl: String, html: String): List<Pair<String, String>> {
        if (!html.contains(".mp4") && !html.contains(".m3u8")) return emptyList()
        val t = html.replace("\\/", "/").replace("&amp;", "&")
        val urlRe = Regex("(?:file|src|url|videoUrl|video_url)[\"']?\\s*:\\s*[\"']((?:https?:)?//[^\"'\\s]+?\\.(?:mp4|m3u8)[^\"'\\s]*)[\"']")
        val qRe = Regex("(?:label|quality|res|height)[\"']?\\s*:\\s*[\"']?[A-Za-z ]{0,8}(\\d{3,4})p?\\b")
        class V(val url: String, val q: Int)
        val l = ArrayList<V>()
        var n = 0
        for (m in Regex("\\{[^{}]{0,700}\\}").findAll(t)) {
            if (n++ > 400) break
            val o = m.value
            var u = urlRe.find(o)?.groupValues?.get(1) ?: continue
            if (u.startsWith("//")) u = "https:$u"
            if (BAD_FILE.containsMatchIn(u)) continue
            val q = qRe.find(o)?.groupValues?.get(1)?.toIntOrNull()?.takeIf { it in 144..4400 } ?: qFromUrl(u)
            l.add(V(absolute(pageUrl, u), q))
        }
        return l.distinctBy { it.url }.sortedByDescending { it.q }.map { mark(it.url, it.q); Pair(it.url, if (it.url.contains(".m3u8")) "m3u8m" else "video") }
    }

    /** PissVids, Analvids, Fullporn, Trexporn: every quality the page holds (KVS player data, <source> tags, script lists), best first, so the Quality menu offers all of them. */
    private fun siteSources(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val all = ArrayList<Pair<String, String>>()
        try { all.addAll(kvs(pageUrl, html, ua)) } catch (_: Throwable) {}
        try { all.addAll(htmlSources(html)) } catch (_: Throwable) {}
        try { all.addAll(jsonSources(pageUrl, html)) } catch (_: Throwable) {}
        val seen = HashSet<String>()
        val found0 = all.filter { seen.add(it.first) }.sortedByDescending { qOf[it.first] ?: 0 }
        // PissVids / AnalVids only: look for the higher qualities of the very same file (anything that goes wrong keeps the old list)
        val found = if (found0.isNotEmpty() && isAv(pageUrl)) { try { avLadder(pageUrl, ua, found0) } catch (_: Throwable) { found0 } } else found0
        if (found.isNotEmpty()) return found
        // nothing playable written in the page: the page's own "Download" links are used instead (they play like normal video files)
        return try { downloadLinks(pageUrl, html, ua) } catch (_: Throwable) { emptyList() }
    }

    private fun isAv(u: String): Boolean = hostOf(u).let { it.contains("pissvids") || it.contains("analvids") }

    /**
     * PissVids / AnalVids only. When the page only gave a low-quality file, the same file address is tried with the higher qualities
     * (1080, 720, 576, 480, 360) written in place of the quality number found in its path. Every try is checked like a real video file;
     * only the ones that answer are added in front. Nothing found is ever removed or changed, so the old behaviour stays as the fallback.
     */
    private fun avLadder(pageUrl: String, ua: String, found: List<Pair<String, String>>): List<Pair<String, String>> {
        val best = found.filter { it.second == "video" }.maxByOrNull { qOf[it.first] ?: qFromUrl(it.first) } ?: return found
        val bq = qOf[best.first] ?: qFromUrl(best.first)
        if (bq <= 0 || bq >= 1080) return found
        val have = found.map { qOf[it.first] ?: qFromUrl(it.first) }.toHashSet()
        val cut = best.first.indexOf('/', 8)
        if (cut < 0) return found
        val head = best.first.substring(0, cut)
        val tail = best.first.substring(cut)
        val path = tail.substringBefore('?')
        val query = tail.substring(path.length)
        val rx = Regex("(?<![0-9])$bq(?![0-9])")
        if (!rx.containsMatchIn(path)) return found
        val want = listOf(1080, 720, 576, 480, 360).filter { it > bq && !have.contains(it) }
        if (want.isEmpty()) return found
        val ok = ConcurrentHashMap<Int, String>()
        val ths = want.map { q ->
            Thread {
                try {
                    val u = head + rx.replace(path, q.toString()) + query
                    if (videoFileOk(u, pageUrl, ua)) ok[q] = u
                } catch (_: Throwable) {}
            }.also { it.start() }
        }
        val end = System.currentTimeMillis() + 6000L
        for (th in ths) try { th.join(maxOf(1L, end - System.currentTimeMillis())) } catch (_: Throwable) {}
        if (ok.isEmpty()) return found
        val add = ok.entries.sortedByDescending { it.key }.map { mark(it.value, it.key); Pair(it.value, "video") }
        return (add + found).distinctBy { it.first }
    }

    /** The video file behind a link: it answers a tiny ranged request with a real video (not a web page). */
    private fun videoFileOk(url: String, ref: String, ua: String): Boolean = try {
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 6_000
        c.readTimeout = 7_000
        c.setRequestProperty("User-Agent", ua)
        if (ref.startsWith("http")) c.setRequestProperty("Referer", ref)
        try { val ck = android.webkit.CookieManager.getInstance().getCookie(url); if (!ck.isNullOrBlank()) c.setRequestProperty("Cookie", ck) } catch (_: Throwable) {}
        c.setRequestProperty("Range", "bytes=0-1")
        val code = c.responseCode
        val ct = (c.contentType ?: "").lowercase()
        try { c.disconnect() } catch (_: Throwable) {}
        (code == 200 || code == 206) && !ct.contains("text/html") && !ct.contains("json")
    } catch (_: Throwable) { false }

    /** "Download" buttons / links of the video page (any order, any quality text): checked in parallel, best quality first. */
    private fun downloadLinks(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val t = html.replace("\\/", "/").replace("&amp;", "&")
        class C(val url: String, val q: Int, val direct: Boolean)
        val cs = ArrayList<C>()
        val aRe = Regex("""<a\b([^>]*)>(.{0,240}?)</a>""", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
        val hRe = Regex("""\b(?:data-href|data-url|href)\s*=\s*["']([^"']+)["']""", RegexOption.IGNORE_CASE)
        val dRe = Regex("download", RegexOption.IGNORE_CASE)
        val fRe = Regex("""/get_file/|\.mp4(?:\?|#|/|$)""", RegexOption.IGNORE_CASE)
        var n = 0
        for (m in aRe.findAll(t)) {
            if (n++ > 1500) break
            val attrs = m.groupValues[1]
            val text = m.groupValues[2].replace(Regex("<[^>]*>"), " ").trim()
            val href = (hRe.find(attrs)?.groupValues?.get(1) ?: continue).trim()
            if (href.isEmpty() || href.startsWith("#") || href.startsWith("javascript", true) || href.startsWith("mailto", true)) continue
            val direct = fRe.containsMatchIn(href)
            if (!direct && !dRe.containsMatchIn("$attrs $text")) continue
            if (BAD_FILE.containsMatchIn(href)) continue
            var u = absolute(pageUrl, href)
            if (!u.startsWith("http")) continue
            // the page's own script adds the session cookie (data-attach-session="PHPSESSID") to the link: done here too when that cookie is known
            val sess = Regex("""data-attach-session\s*=\s*["']([^"']+)["']""", RegexOption.IGNORE_CASE).find(attrs)?.groupValues?.get(1)
            if (sess != null && !u.contains("$sess=")) {
                try {
                    val ck = android.webkit.CookieManager.getInstance().getCookie(u) ?: ""
                    val v = ck.split(";").map { it.trim() }.firstOrNull { it.startsWith("$sess=") }
                    if (v != null) u += (if (u.contains("?")) "&" else "?") + v
                } catch (_: Throwable) {}
            }
            val q = Regex("""(\d{3,4})\s*p""", RegexOption.IGNORE_CASE).find("$text $attrs")?.groupValues?.get(1)?.toIntOrNull()?.takeIf { it in 144..4400 } ?: qFromUrl(u)
            cs.add(C(u, q, direct))
        }
        val list = cs.distinctBy { it.url }.sortedByDescending { it.q }.take(6)
        if (list.isEmpty()) return emptyList()
        val ok = java.util.concurrent.ConcurrentHashMap<String, Boolean>()
        val ths = list.map { c -> Thread { if (videoFileOk(c.url, pageUrl, ua)) ok[c.url] = true }.also { it.start() } }
        for (th in ths) try { th.join(9000) } catch (_: Throwable) {}
        var res = list.filter { ok.containsKey(it.url) }
        if (res.isEmpty()) res = list.filter { it.direct }   // last try: plain file links are handed to the player even if the check failed
        return res.map { mark(it.url, it.q); Pair(it.url, "video") }
    }

    // ------------------------------------------------------------------ xHamster

    /** Plain playlists (every quality in one list) and plain ".../1080p.h264.mp4" files written in the page. Every playlist is checked before it is offered. */
    private fun xhamster(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val t = html.replace("\\/", "/").replace("&amp;", "&")
        val masters = ArrayList<Pair<String, String>>()
        val singles = ArrayList<Triple<String, Int, String>>()   // address, quality, kind
        val seen = HashSet<String>()
        for (m in Regex("https://[A-Za-z0-9.\\-]*xhcdn\\.com/[^\"'\\s<>\\\\]+?\\.m3u8[^\"'\\s<>\\\\]*").findAll(t)) {
            val u = m.value
            if (!seen.add(u) || seen.size > 8) continue
            if (u.contains("_TPL_")) {
                // template playlist: one playlist per quality listed in "multi=426x240:240p,..."
                val multi = Regex("multi=([^/]+)").find(u)?.groupValues?.get(1) ?: continue
                for (q in Regex("(\\d{3,4})p").findAll(multi).map { it.groupValues[1].toInt() }.distinct()) {
                    val one = u.replace("_TPL_", q.toString() + "p")
                    if (playlistOk(one, pageUrl, ua)) singles.add(Triple(one, q, "m3u8"))
                }
            } else if (playlistOk(u, pageUrl, ua)) masters.add(Pair(u, "m3u8m"))
        }
        for (m in Regex("https://[A-Za-z0-9.\\-]*xhcdn\\.com/[^\"'\\s<>\\\\]+?(\\d{3,4})p\\.h264\\.mp4[^\"'\\s<>\\\\]*").findAll(t)) {
            if (singles.none { it.first == m.value }) singles.add(Triple(m.value, m.groupValues[1].toIntOrNull() ?: 0, "video"))
        }
        val out = ArrayList<Pair<String, String>>(masters)
        singles.distinctBy { it.first }.sortedByDescending { it.second }.forEach { mark(it.first, it.second); out.add(Pair(it.first, it.third)) }
        return out
    }

    // ------------------------------------------------------------------ HQporner

    private val hqRef = ConcurrentHashMap<String, String>()

    /** The page address a video file must be asked with (HQporner's files answer 404 to a wrong Referer). */
    fun refFor(url: String, page: String): String = hqRef[url] ?: page

    /** HQporner video page on the plain host -> the mobile host (it answers where the plain host says "page not found"). */
    fun mobileHq(u: String): String {
        val h = hostOf(u)
        if ((h == "hqporner.com" || h == "www.hqporner.com") && u.contains("/hdporn/")) return u.replaceFirst(h, "m.hqporner.com")
        return u
    }

    /** The same HQporner page on the other host name (m. <-> plain); null when it is not an HQporner page. */
    fun otherHqHost(u: String): String? {
        val h = hostOf(u)
        if (!h.contains("hqporner.com") || !u.contains("/hdporn/")) return null
        return u.replaceFirst(h, if (h.startsWith("m.")) "hqporner.com" else "m.hqporner.com")
    }

    /** The video page only holds an iframe (mydaddy.cc/video/..); that small page is fetched and its mp4/m3u8 addresses are read. */
    private fun hqporner(pageUrl: String, html: String, ua: String): List<Pair<String, String>> {
        val rx = Regex("(?:https?:)?//(?:[A-Za-z0-9-]+\\.)?mydaddy\\.cc/video/[A-Za-z0-9]+/?")
        var e = rx.find(html)?.value
        var from = pageUrl
        if (e == null) {
            // this host said "not found" (or could not be read): the same page is asked on the other host names
            val path = try { URI(pageUrl).rawPath ?: "" } catch (_: Throwable) { "" }
            if (path.startsWith("/hdporn/")) {
                for (h in listOf("m.hqporner.com", "hqporner.com", "www.hqporner.com")) {
                    if (h == hostOf(pageUrl)) continue
                    val u = "https://$h$path"
                    val t = try { DirectVideo.fetch(u, "https://$h/", ua) } catch (_: Throwable) { null } ?: continue
                    val f = rx.find(t)?.value
                    if (f != null) { e = f; from = u; break }
                }
            }
        }
        if (e == null) return emptyList()
        val embed = if (e.startsWith("//")) "https:$e" else e
        // the website's own "native player" block lists every quality (360p / 720p / 1080p ...) as plain files; the small embed page is the backup
        val short = e.removePrefix("https:").let { if (it.startsWith("//")) it else "//" + it.substringAfter("//") }
        class V(val url: String, val q: Int)
        fun parse(raw: String): List<V> {
            val t = raw.replace("\\/", "/").replace("&amp;", "&")
            val out = ArrayList<V>()
            for (m in Regex("(?:https?:)?//[^\"'\\s\\\\<>]+?\\.(?:mp4|m3u8)[^\"'\\s\\\\<>]*").findAll(t)) {
                var u = m.value
                if (u.startsWith("//")) u = "https:$u"
                if (BAD_FILE.containsMatchIn(u)) continue
                val q = Regex("(\\d{3,4})p?\\.(?:mp4|m3u8)").find(u)?.groupValues?.get(1)?.toIntOrNull() ?: qFromUrl(u)
                out.add(V(u, q))
            }
            return out.distinctBy { it.url }
        }
        // The video servers behind the page change from one request to the next and some of them are dead (404).
        // So the list is asked again (up to 4 times) until every quality has a server that really answers; the best answer of each quality is kept.
        val best = java.util.concurrent.ConcurrentHashMap<Int, V>()
        var wanted: Set<Int> = emptySet()
        val t0 = System.currentTimeMillis()
        for (attempt in 0 until 4) {
            if (attempt > 0 && System.currentTimeMillis() - t0 > 24_000L) break
            var cands: List<V> = emptyList()
            // the website has two players ("native" and "alternative"); when one gives nothing that works, the other one is asked next time
            val nat = "https://" + hostOf(from) + "/blocks/nativeplayer.php?i=" + short
            val alt = "https://" + hostOf(from) + "/blocks/altplayer.php?i=" + short
            for (src in (if (attempt % 2 == 0) listOf(nat, alt, embed) else listOf(alt, nat, embed))) {
                try { DirectVideo.fetch(src, from, ua)?.let { cands = parse(it) } } catch (_: Throwable) {}
                if (cands.isNotEmpty()) break
            }
            if (cands.isEmpty()) continue
            if (wanted.isEmpty()) wanted = cands.map { it.q }.toSet()
            val todo = cands.filter { !best.containsKey(it.q) }.take(6)
            val ths = todo.map { v ->
                Thread {
                    if (v.url.contains(".m3u8")) { best[v.q] = v; return@Thread }
                    for (r in listOf("https://mydaddy.cc/", embed, from)) {
                        if (reachable(v.url, r, ua)) {
                            if (hqRef.size > 100) hqRef.clear()
                            hqRef[v.url] = r
                            best[v.q] = v
                            return@Thread
                        }
                    }
                }.also { it.start() }
            }
            for (t in ths) try { t.join(9000) } catch (_: Throwable) {}
            if (best.keys.containsAll(wanted)) break
        }
        return best.values.sortedByDescending { it.q }.map { mark(it.url, it.q); Pair(it.url, if (it.url.contains(".m3u8")) "m3u8m" else "video") }
    }

    /** Files whose link is tied to the IP that asked for the page (the server answers 403 "Wrong IP" to another one). */
    fun ipBound(url: String): Boolean = hostOf(url).contains("fullporn") || hostOf(url).contains("trexporn") || hostOf(url).contains("pissvids") || hostOf(url).contains("analvids")

    /** The page is asked again right now and the same quality gets a new link (blocking). null = nothing found. */
    fun freshLink(pageUrl: String, failed: String, ua: String): String? {
        val raw = DirectVideo.fetch(pageUrl, "", ua) ?: return null
        val l = extract(pageUrl, raw.replace("\\/", "/"), ua)
        if (l.isEmpty()) return null
        val q = qOf[failed] ?: qFromUrl(failed)
        return (l.firstOrNull { (qOf[it.first] ?: 0) == q } ?: l.first()).first
    }

    // ------------------------------------------------------------------ helpers

    /** The text from the bracket at [start] ('[' or '{') to its matching closing bracket (strings are skipped). */
    private fun balanced(s: String, start: Int): String? {
        val open = s[start]
        val close = if (open == '[') ']' else '}'
        var depth = 0
        var inStr = false
        var esc = false
        var i = start
        val end = minOf(s.length, start + 400_000)
        while (i < end) {
            val c = s[i]
            if (inStr) {
                if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') inStr = false
            } else {
                if (c == '"') inStr = true
                else if (c == open) depth++
                else if (c == close) { depth--; if (depth == 0) return s.substring(start, i + 1) }
            }
            i++
        }
        return null
    }

    private fun absolute(base: String, u: String): String =
        try { URI(base).resolve(u.replace("\\/", "/").replace(" ", "%20")).toString() } catch (_: Throwable) { u }

    private fun hostOf(u: String): String = try { URI(u).host?.lowercase() ?: "" } catch (_: Throwable) { "" }
}
