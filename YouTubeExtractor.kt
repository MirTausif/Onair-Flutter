package com.onair.tv

import org.schabi.newpipe.extractor.NewPipe
import org.schabi.newpipe.extractor.downloader.Downloader
import org.schabi.newpipe.extractor.downloader.Request
import org.schabi.newpipe.extractor.downloader.Response
import org.schabi.newpipe.extractor.stream.DeliveryMethod
import org.schabi.newpipe.extractor.stream.StreamInfo
import org.schabi.newpipe.extractor.stream.StreamType // pass17
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * YouTube extractor — STANDALONE, NOT wired into the app yet.
 *
 * Ruposh will say later when and where to plug it in. This file only does one job:
 * a YouTube link in -> the real playable stream(s) out, using the open-source
 * NewPipe Extractor library (v0.27.1, GPL-3.0 — see YOUTUBE-README.txt).
 *
 * Why a library and not SnapTube's code: SnapTube is closed-source, its extractor
 * cannot be copied out of its APK. NewPipe Extractor is built for exactly this job
 * and its team ships a fix within days when YouTube changes its code.
 *
 * Blocking: call extract() only from a background thread, never the main thread.
 * No YouTube account, no API key is needed.
 */
object YouTubeExtractor {

    /** One playable stream found for a video. Only muxed (video+audio) streams are picked here. */
    class YouTubeStream(
        val url: String,
        val height: Int,          // 360, 720 ...
        val itag: Int,            // YouTube format id, 18 = 360p mp4, 22 = 720p mp4
        val isVideoOnly: Boolean,
        val delivery: String      // "PROGRESSIVE_HTTP" for the streams this file picks
    ) {
        val label: String get() = "${height}p"
    }

    /** Adaptive video-only rendition (1080p/1440p/2160p, incl. 60fps). */
    class AdaptiveVideo(val url:String,val height:Int,val width:Int,val fps:Int,val bitrate:Int,val itag:Int,val codec:String){
        val label:String get()=height.toString()+"p"+if(fps>30)fps.toString() else ""
    }
    class AdaptiveAudio(val url:String,val bitrate:Int,val itag:Int,val codec:String,val lang:String,val trackType:String="") // pass17

    /** One real caption track of this exact video (never invented in JS). */
    class CaptionTrack(val url:String,val lang:String,val name:String,val auto:Boolean){
        val key:String get()=lang.lowercase()+"|"+if(auto)"asr" else "manual"
    }

    /** Everything the player needs for one video. */
    class YouTubeVideo(
        val videoId: String,
        val pageUrl: String,
        val title: String,
        val uploader: String,
        val durationSec: Long,    // -1 when YouTube does not say (live)
        val thumbnailUrl: String,
        val streams: List<YouTubeStream>,   // muxed progressive mp4, best first
        val hlsUrl: String,       // "" when none — fallback for live / high-quality
        val dashMpdUrl: String,   // "" when none
        val adaptive: List<AdaptiveVideo> = emptyList(), // video-only, best first
        val audios: List<AdaptiveAudio> = emptyList(),   // audio-only, best first
        val captions: List<CaptionTrack> = emptyList(),  // real caption tracks, manual first
        val liveFlag: Boolean = false // pass17: real streamType, not duration guess
    ) {
        /** Best muxed stream (highest height, 720p max in practice). null = no muxed stream. */
        val best: YouTubeStream? get() = streams.firstOrNull()
        // pass17: premiere/upcoming also has no duration — that is not live.
        val isLive: Boolean get() = liveFlag
    }

    /** Why extraction failed — shown to the user, never a stack trace. */
    class YouTubeExtractException(val kind: String, message: String) : Exception(message) {
        companion object {
            const val NOT_YOUTUBE = "not_youtube"
            const val NO_STREAM = "no_stream"
            const val NETWORK = "network"
            const val EXTRACTOR_BROKEN = "extractor_broken"
        }
    }

    private const val UA =
        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"

    @Volatile
    private var inited = false

    /**
     * Signed-in YouTube session cookies (Step 4 of the separate-login plan),
     * set by MainActivity from the app's private storage after sign-in.
     * The downloader sends them only to youtube.com, so age-restricted and
     * account-only videos extract like they do in a signed-in browser.
     * Empty = signed out (the old behaviour).
     */
    @Volatile
    var sessionCookies: String = ""

    /** OAuth access token from device-code sign-in (Step 3 fix). */
    @Volatile
    var accessToken: String = ""

    /** Dub language chosen in the Audio track sheet ("" = original). TempPlayer picks it. */
    @Volatile var audioLangPref: String = ""

    /** Caption track key chosen in the Captions sheet ("lang|manual"/"lang|asr", "" = off).
        TempPlayer merges that exact track only if this video really has it. */
    @Volatile var captionPref: String = ""

    /** True only on the anonymous-retry thread: downloader sends no session. */
    private val anonRetry = ThreadLocal.withInitial { false }

    // pass21: token-only session 401 -> MainActivity refreshes once, returns new token (or "")
    @Volatile
    var onAuth401: (() -> String)? = null

    /** NewPipe needs a Downloader once. Safe to call many times; only the first call inits. */
    @Synchronized
    fun init() {
        if (inited) return
        NewPipe.init(HttpUrlConnectionDownloader())
        inited = true
    }

    /**
     * The video id from any YouTube link shape:
     * watch?v=..., youtu.be/..., /shorts/..., /embed/..., /live/..., music.youtube.com.
     * null = not a YouTube video link.
     */
    fun videoIdOf(pageUrl: String): String? {
        val u = pageUrl.trim()
        // (?![A-Za-z0-9_-]) = exactly 11 chars: a longer id-like value (a
        // playlist or channel id after ?v=) must not be cut down to 11 chars
        // and mistaken for a video id.
        val patterns = listOf(
            Regex("[?&]v=([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"),
            Regex("youtu\\.be/([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"),
            Regex("/shorts/([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"),
            Regex("/embed/([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"),
            Regex("/live/([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"),
            Regex("/v/([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])")
        )
        for (p in patterns) {
            val m = p.find(u)
            if (m != null) return m.groupValues[1]
        }
        return null
    }

    fun isYouTubeUrl(pageUrl: String): Boolean {
        val h = try {
            java.net.URI(pageUrl).host?.lowercase() ?: ""
        } catch (_: Throwable) {
            ""
        }
        return h == "youtube.com" || h.endsWith(".youtube.com") ||
            h == "youtu.be" || h == "music.youtube.com"
    }

    /**
     * Extract one video. Blocking — background thread only.
     * The stream URLs YouTube gives expire after a few hours, so ALWAYS call this
     * fresh at play time and NEVER save a stream URL for later.
     */
    @Throws(YouTubeExtractException::class)
    fun extract(pageUrl: String): YouTubeVideo {
        try {
            return extractOnce(pageUrl)
        } catch (e: YouTubeExtractException) {
            if (e.kind == YouTubeExtractException.NOT_YOUTUBE ||
                e.kind == YouTubeExtractException.NETWORK) throw e
            // Signed-in session injected into a non-WEB client request can make
            // YouTube answer UNPLAYABLE; one anonymous retry (2026-12-19 audit).
            val signedIn = sessionCookies.isNotEmpty() || accessToken.isNotEmpty()
            if (signedIn) {
                anonRetry.set(true)
                try { return extractOnce(pageUrl) } catch (_: YouTubeExtractException) {
                } finally { anonRetry.set(false) }
            }
            // 2026-12-19 19:56 phone verdict: Shorts UNPLAYABLE even signed OUT,
            // so session injection was not the (only) cause. Direct VISIONOS
            // player request — the anonymous no-PO-token client NewPipe dev /
            // yt-dlp use — as a real fallback extraction path. No cookies, no
            // token, no PO-token forgery; plain-url formats only.
            val id = videoIdOf(pageUrl) ?: throw e
            try { return visionosExtract(id) } catch (_: Throwable) { throw e }
        }
    }

    // Pre-resolved videos: a touch on a card starts extract() early so play starts sooner.
    // One-shot (taken on use) and short-lived, because stream URLs expire.
    private class Warm(val at: Long, val task: java.util.concurrent.FutureTask<YouTubeVideo>)
    private val warmMap = java.util.concurrent.ConcurrentHashMap<String, Warm>()
    private val warmPool = java.util.concurrent.Executors.newFixedThreadPool(2) { r ->
        Thread(r, "yt-warm").also { it.isDaemon = true }
    }

    fun warm(pageUrl: String) {
        val id = videoIdOf(pageUrl) ?: return
        val now = System.currentTimeMillis()
        warmMap.entries.removeIf { now - it.value.at > 10 * 60_000L }
        if (warmMap.size >= 8 || warmMap.containsKey(id)) return
        val t = java.util.concurrent.FutureTask<YouTubeVideo>(java.util.concurrent.Callable { extract(pageUrl) })
        if (warmMap.putIfAbsent(id, Warm(now, t)) == null) warmPool.execute(t)
    }

    /** Same result as extract(), but joins a warm/in-flight extraction when there is one. */
    @Throws(YouTubeExtractException::class)
    fun extractFast(pageUrl: String): YouTubeVideo {
        val id = videoIdOf(pageUrl)
        val w = if (id != null) warmMap.remove(id) else null
        if (w != null && System.currentTimeMillis() - w.at < 10 * 60_000L) {
            try { return w.task.get() } catch (e: InterruptedException) { throw e } catch (_: Throwable) { /* fall back to a fresh extract */ }
        }
        return extract(pageUrl)
    }

    /** Direct InnerTube VISIONOS player request. Throws on any non-OK playability. */
    private fun visionosExtract(id: String): YouTubeVideo {
        val body = org.json.JSONObject()
            .put("context", org.json.JSONObject().put("client", org.json.JSONObject()
                .put("clientName", "VISIONOS").put("clientVersion", "1.04")
                .put("deviceMake", "Apple").put("deviceModel", "RealityDevice17,1")
                .put("osName", "visionOS").put("osVersion", "26.6.0.23O770")
                .put("platform", "MOBILE").put("clientScreen", "WATCH")
                .put("hl", "en").put("gl", "US")))
            .put("videoId", id).put("contentCheckOk", true).put("racyCheckOk", true)
            .toString()
        val c = URL("https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false")
            .openConnection() as HttpURLConnection
        c.requestMethod = "POST"; c.connectTimeout = 10000; c.readTimeout = 15000
        c.setRequestProperty("User-Agent",
            "com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)")
        c.setRequestProperty("X-Goog-Api-Format-Version", "2")
        c.setRequestProperty("Content-Type", "application/json")
        c.doOutput = true
        c.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
        val text = (if (c.responseCode in 200..299) c.inputStream else c.errorStream)
            ?.bufferedReader(Charsets.UTF_8)?.readText() ?: ""
        val root = org.json.JSONObject(text)
        val status = root.optJSONObject("playabilityStatus")?.optString("status") ?: ""
        if (status != "OK") throw YouTubeExtractException(
            YouTubeExtractException.NO_STREAM, "This video is not available on YouTube.")
        val sd = root.optJSONObject("streamingData") ?: throw YouTubeExtractException(
            YouTubeExtractException.NO_STREAM, "No playable stream was found for this video.")
        val muxed = ArrayList<YouTubeStream>(); val adaptive = ArrayList<AdaptiveVideo>()
        val audios = ArrayList<AdaptiveAudio>()
        fun fmt(f: org.json.JSONObject) {
            val url = f.optString("url"); if (!url.startsWith("https://")) return // ciphered: skip, never decipher
            val mime = f.optString("mimeType"); val itag = f.optInt("itag")
            val codec = Regex("codecs=\"([^\"]+)").find(mime)?.groupValues?.get(1) ?: ""
            val h = f.optInt("height"); val br = f.optInt("bitrate")
            when {
                mime.startsWith("audio/") -> {
                    val at = f.optJSONObject("audioTrack")
                    val disp = at?.optString("displayName") ?: ""
                    val lang = (at?.optString("id") ?: "").substringBefore('.')
                    audios.add(AdaptiveAudio(url, br / 1000, itag, codec, lang,
                        if (disp.contains("original", true)) "ORIGINAL" else disp))
                }
                f.has("audioQuality") -> if (h > 0) muxed.add(YouTubeStream(url, h, itag, false, "PROGRESSIVE_HTTP"))
                h > 0 -> adaptive.add(AdaptiveVideo(url, h, f.optInt("width"), f.optInt("fps"), br, itag, codec))
            }
        }
        for (k in listOf("formats", "adaptiveFormats")) {
            val arr = sd.optJSONArray(k) ?: continue
            for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { fmt(it) }
        }
        muxed.sortByDescending { it.height }
        adaptive.sortWith(compareByDescending<AdaptiveVideo> { it.height }.thenByDescending { it.fps }.thenByDescending { it.bitrate })
        audios.sortWith(compareByDescending<AdaptiveAudio> {
            it.trackType.isEmpty() || it.trackType.contains("ORIGINAL", true)
        }.thenByDescending { it.bitrate })
        val hls = sd.optString("hlsManifestUrl").takeIf { it.startsWith("https://") } ?: ""
        if (muxed.isEmpty() && adaptive.isEmpty() && audios.isEmpty() && hls.isBlank())
            throw YouTubeExtractException(YouTubeExtractException.NO_STREAM,
                "No playable stream was found for this video.")
        // Real caption tracks of this exact video (manual + auto-generated).
        val captions = ArrayList<CaptionTrack>()
        try {
            val tracks = root.optJSONObject("captions")
                ?.optJSONObject("playerCaptionsTracklistRenderer")
                ?.optJSONArray("captionTracks")
            if (tracks != null) for (i in 0 until tracks.length()) {
                val t = tracks.optJSONObject(i) ?: continue
                val url = t.optString("baseUrl")
                val lang = t.optString("languageCode")
                if (!url.startsWith("https://") || lang.isBlank()) continue
                val nm = t.optJSONObject("name")
                val name = nm?.optString("simpleText")?.takeIf { it.isNotBlank() }
                    ?: nm?.optJSONArray("runs")?.optJSONObject(0)?.optString("text") ?: lang
                captions.add(CaptionTrack(url, lang, name, t.optString("kind") == "asr"))
            }
        } catch (_: Throwable) {}
        val vd = root.optJSONObject("videoDetails")
        val thumbs = vd?.optJSONObject("thumbnail")?.optJSONArray("thumbnails")
        return YouTubeVideo(
            videoId = id, pageUrl = "https://www.youtube.com/watch?v=$id",
            title = vd?.optString("title") ?: "", uploader = vd?.optString("author") ?: "",
            durationSec = vd?.optString("lengthSeconds")?.toLongOrNull() ?: -1L,
            thumbnailUrl = thumbs?.optJSONObject(thumbs.length() - 1)?.optString("url") ?: "",
            streams = muxed, hlsUrl = hls, dashMpdUrl = "",
            adaptive = adaptive, audios = audios,
            captions = captions.distinctBy { it.key }.sortedBy { it.auto },
            liveFlag = vd?.optBoolean("isLive") ?: false)
    }

    @Throws(YouTubeExtractException::class)
    private fun extractOnce(pageUrl: String): YouTubeVideo {
        // A non-YouTube link that happens to carry a ?v= parameter must not
        // reach NewPipe at all — reject it here with the honest message.
        if (!isYouTubeUrl(pageUrl)) {
            throw YouTubeExtractException(
                YouTubeExtractException.NOT_YOUTUBE,
                "This is not a YouTube video link."
            )
        }
        val id = videoIdOf(pageUrl)
            ?: throw YouTubeExtractException(
                YouTubeExtractException.NOT_YOUTUBE,
                "This is not a YouTube video link."
            )
        val info: StreamInfo = try {
            init() // pass20: init Error/NoClassDefFound escaped raw
            StreamInfo.getInfo("https://www.youtube.com/watch?v=$id")
        } catch (e: java.io.IOException) {
            throw YouTubeExtractException(
                YouTubeExtractException.NETWORK,
                "YouTube could not be reached. Check the internet and try again."
            )
        } catch (e: Throwable) { // pass21: Error (NoClassDefFound) escaped raw
            // Age-restricted / login-only / removed videos land here, and so does a
            // YouTube change that broke this extractor version (then bump the version).
            val chainE = generateSequence<Throwable>(e) { it.cause }.take(5).toList() // pass19
            if (chainE.any { it is java.io.IOException }) throw YouTubeExtractException(YouTubeExtractException.NETWORK, "YouTube could not be reached. Check the internet and try again.") // pass19: wrapped IOException was "extractor broken"
            val msg = chainE.asSequence() // pass17: cause chain
                .joinToString(" ") { it.javaClass.simpleName + " " + (it.message ?: "") }.lowercase()
            if (msg.contains("not a bot") || msg.contains("recaptcha") || msg.contains("captcha") ||
                Regex("\\b429\\b").containsMatchIn(msg) || msg.contains("too many requests") || msg.contains("throttl")) { // pass19
                throw YouTubeExtractException(
                    YouTubeExtractException.NO_STREAM,
                    "YouTube is rate-limiting or bot-checking this connection. Wait a bit, then tap Retry."
                )
            }
            if (Regex("age[- ]?restrict|agerestricted|confirm your age|inappropriate").containsMatchIn(msg)) { // pass17
                throw YouTubeExtractException(
                    YouTubeExtractException.NO_STREAM,
                    if (sessionCookies.isNotEmpty() || accessToken.isNotEmpty())
                        "This video is age-restricted on YouTube — your YouTube session may have expired. Sign in again from the YouTube menu."
                    else
                        "This video is age-restricted on YouTube. Sign in from the YouTube menu with an adult account, then try again."
                )
            }
            if (msg.contains("not available in your country") || msg.contains("geographic")) {
                throw YouTubeExtractException(YouTubeExtractException.NO_STREAM,
                    "This video is not available in your country on YouTube.") // pass17
            }
            if (msg.contains("members-only") || msg.contains("members only")) {
                throw YouTubeExtractException(YouTubeExtractException.NO_STREAM,
                    "This video is for channel members on YouTube.") // pass17
            }
            if (msg.contains("login_required") || msg.contains("sign in") || msg.contains("login")) {
                throw YouTubeExtractException(
                    YouTubeExtractException.NO_STREAM,
                    if (sessionCookies.isNotEmpty() || accessToken.isNotEmpty())
                        "This video still needs a login — your YouTube session may have expired. Sign in again from the YouTube menu."
                    else
                        "This video needs a YouTube login. Sign in from the YouTube menu to play it."
                )
            }
            // Removed / private / unavailable is NOT "YouTube changed something" —
            // say so plainly instead of blaming the extractor version.
            // 2026-12-19 Shorts screenshot: ContentNotAvailableException /
            // playabilityStatus UNPLAYABLE landed in EXTRACTOR_BROKEN below.
            if (msg.contains("contentnotavailable") || msg.contains("unplayable") ||
                msg.contains("unavailable") || msg.contains("private") ||
                msg.contains("removed") || msg.contains("deleted") ||
                msg.contains("not found")
            ) {
                throw YouTubeExtractException(
                    YouTubeExtractException.NO_STREAM,
                    "This video is not available on YouTube."
                )
            }
            throw YouTubeExtractException(
                YouTubeExtractException.EXTRACTOR_BROKEN,
                "YouTube changed something and this extractor version stopped working."
            )
        }

        // Muxed = video + audio in ONE file (what the chunk-downloader plays).
        // YouTube only offers these up to 720p; 1080p+ is video-only (needs a
        // separate audio stream merged in — NOT in this version, use hlsUrl then).
        val muxed = ArrayList<YouTubeStream>()
        try {
            for (s in info.videoStreams ?: emptyList()) { try { // pass19: one bad stream must not drop the rest
                if (s.isVideoOnly) continue
                if (s.deliveryMethod != DeliveryMethod.PROGRESSIVE_HTTP) continue
                val url = try {
                    s.content
                } catch (_: Throwable) {
                    ""
                }
                if (!url.startsWith("https://")) continue // pass20: cleartext stream URL
                val h = try {
                    s.height
                } catch (_: Throwable) {
                    0
                }
                if (h <= 0) continue
                muxed.add(YouTubeStream(url, h, try { s.itag } catch (_: Throwable) { 0 }, false, "PROGRESSIVE_HTTP")) // pass19
            } catch (_: Throwable) {} }
        } catch (_: Throwable) {
            // fall through to the NO_STREAM check below
        }
        muxed.sortByDescending { it.height }
        // Adaptive renditions: 1080p+ (incl. 1440p/2160p60) are video-only on
        // YouTube; the player merges one with an audio stream (MergingMediaSource).
        val adaptive = ArrayList<AdaptiveVideo>()
        try { for (v in info.videoOnlyStreams ?: emptyList()) { try { // pass19
            if (v.deliveryMethod != DeliveryMethod.PROGRESSIVE_HTTP) continue
            val url = try { v.content } catch (_: Throwable) { "" }
            if (!url.startsWith("https://")) continue // pass20
            val h = try { v.height } catch (_: Throwable) { 0 }
            if (h <= 0) continue
            adaptive.add(AdaptiveVideo(url,h,try{v.width}catch(_:Throwable){0},
                try{v.fps}catch(_:Throwable){0},try{v.bitrate}catch(_:Throwable){0},
                try{v.itag}catch(_:Throwable){0},try{v.codec?:""}catch(_:Throwable){""}))
        } catch (_: Throwable) {} } } catch (_: Throwable) {} // pass19
        adaptive.sortWith(compareByDescending<AdaptiveVideo>{it.height}.thenByDescending{it.fps}.thenByDescending{it.bitrate})
        val audios = ArrayList<AdaptiveAudio>()
        try { for (a in info.audioStreams ?: emptyList()) { try { // pass19
            if (a.deliveryMethod != DeliveryMethod.PROGRESSIVE_HTTP) continue
            val url = try { a.content } catch (_: Throwable) { "" }
            if (!url.startsWith("https://")) continue // pass20
            audios.add(AdaptiveAudio(url,try{a.averageBitrate}catch(_:Throwable){0},
                try{a.itag}catch(_:Throwable){0},try{a.codec?:""}catch(_:Throwable){""},
                try{a.audioLocale?.language?:""}catch(_:Throwable){""},
                try{ // pass17: dubbed/descriptive track must not win on bitrate alone
                    val m = a.javaClass.methods.firstOrNull { it.name == "getAudioTrackType" } // pass18: type first, id never contains ORIGINAL
                        ?: a.javaClass.methods.firstOrNull { it.name == "getAudioTrackId" }
                    m?.invoke(a)?.toString() ?: ""
                }catch(_:Throwable){""}))
        } catch (_: Throwable) {} } } catch (_: Throwable) {} // pass19
        audios.sortWith(compareByDescending<AdaptiveAudio> { // pass17: original first
            it.trackType.isEmpty() || it.trackType.contains("ORIGINAL", true)
        }.thenByDescending { it.bitrate })

        // Real caption tracks via NewPipe subtitles (reflection: getter/field
        // shape differs across extractor versions; a track is only kept when
        // its own URL + language are actually read — nothing is invented).
        val captions = ArrayList<CaptionTrack>()
        try {
            val subs = (try { info.javaClass.getMethod("getSubtitles").invoke(info) } catch (_: Throwable) { null }
                ?: try { info.javaClass.getField("subtitles").get(info) } catch (_: Throwable) { null })
                as? List<*> ?: emptyList<Any>()
            fun prop(o: Any, vararg names: String): Any? {
                for (n in names) {
                    try { return o.javaClass.getMethod(n).invoke(o) } catch (_: Throwable) {}
                    try { return o.javaClass.getField(n.removePrefix("get").replaceFirstChar { it.lowercase() }).get(o) } catch (_: Throwable) {}
                }
                return null
            }
            for (s in subs) {
                if (s == null) continue
                try {
                    val url = prop(s, "getContent", "getUrl")?.toString() ?: ""
                    val lang = prop(s, "getLanguageTag", "getLanguageCode", "getLanguage")?.toString() ?: ""
                    if (!url.startsWith("https://") || lang.isBlank()) continue
                    val fmt = prop(s, "getFormat")?.toString() ?: ""
                    if (fmt.isNotBlank() && !fmt.contains("VTT", true) && !url.contains("timedtext")) continue
                    val auto = prop(s, "isAutoGenerated", "getAutoGenerated") as? Boolean ?: false
                    val name = prop(s, "getDisplayLanguageName", "getName")?.toString()
                        ?.takeIf { it.isNotBlank() } ?: lang
                    captions.add(CaptionTrack(url, lang, name, auto))
                } catch (_: Throwable) {}
            }
        } catch (_: Throwable) {}

        val hls = try { // pass21: https only, like muxed/adaptive/audio
            (info.hlsUrl ?: "").takeIf { it.startsWith("https://") } ?: ""
        } catch (_: Throwable) {
            ""
        }
        val dash = try {
            (info.dashMpdUrl ?: "").takeIf { it.startsWith("https://") } ?: ""
        } catch (_: Throwable) {
            ""
        }
        if (muxed.isEmpty() && adaptive.isEmpty() && audios.isEmpty() && hls.isBlank() && dash.isBlank()) { // pass20: audio-only/podcast was NO_STREAM
            throw YouTubeExtractException(
                YouTubeExtractException.NO_STREAM,
                "No playable stream was found for this video."
            )
        }
        val thumb = try {
            info.thumbnails?.maxByOrNull { it.height }?.url ?: ""
        } catch (_: Throwable) {
            ""
        }
        return YouTubeVideo(
            videoId = id,
            pageUrl = "https://www.youtube.com/watch?v=$id",
            title = try {
                info.name ?: ""
            } catch (_: Throwable) {
                ""
            },
            uploader = try {
                info.uploaderName ?: ""
            } catch (_: Throwable) {
                ""
            },
            durationSec = try {
                info.duration
            } catch (_: Throwable) {
                -1L
            },
            thumbnailUrl = thumb,
            streams = muxed,
            hlsUrl = hls,
            dashMpdUrl = dash,
            adaptive = adaptive,
            audios = audios,
            captions = captions.distinctBy { it.key }.sortedBy { it.auto },
            liveFlag = run { val t = try { info.streamType } catch (_: Throwable) { null }
                t == StreamType.LIVE_STREAM || t == StreamType.AUDIO_LIVE_STREAM } // pass17
        )
    }

    /**
     * The Downloader NewPipe Extractor needs, built on plain HttpURLConnection —
     * no extra network library added to the app for this. Only text (HTML/JSON)
     * is fetched here, never video bytes.
     */
    private class HttpUrlConnectionDownloader : Downloader() {
        // pass23 K#2: bearer 401 -> refresh once (onAuth401, single-flight in
        // MainActivity), retry exactly once; stale bearer with a cookie
        // session falls back to cookie/SAPISIDHASH like innerTubePost.
        // Identity snapshots frozen across attempts; executeOnce23 never
        // retries, so no loop. Code+body carried in Triple -- no Response API guess.
        override fun execute(request: Request): Response {
            val sess23: String = sessionCookies
            val tok23: String = accessToken
            // Body rides along (third) so the 400 check below can read it
            // without guessing a Response body accessor.
            val first23: Triple<Int, Response, String> = executeOnce23(request, sess23, tok23)
            if (tok23.isEmpty() || (first23.first != 401 && first23.first != 400)) return first23.second
            val uri23: java.net.URI? = try { java.net.URI(request.url()) } catch (_: Throwable) { null }
            val host23: String = uri23?.host?.lowercase() ?: ""
            // Bearer is really sent only on a WEB-family, non-anonymous
            // InnerTube request (same gate as executeOnce23) -- retrying
            // any other request would resend it byte-identical.
            val client23: String = try {
                request.headers().entries.firstOrNull {
                    it.key.equals("X-YouTube-Client-Name", true)
                }?.value?.firstOrNull() ?: ""
            } catch (_: Throwable) { "" }
            val bearerUsed23: Boolean = !anonRetry.get() &&
                (client23.isEmpty() || client23 in
                    listOf("1", "2", "56", "57", "67", "WEB", "MWEB", "TVHTML5", "WEB_REMIX", "WEB_CREATOR")) &&
                uri23?.scheme?.lowercase() == "https" &&
                (host23 == "youtube.com" || host23.endsWith(".youtube.com")) &&
                request.url().contains("/youtubei/v1/")
            if (!bearerUsed23) return first23.second
            // Anchor 2026-12-20: a stored Bearer beside a cookie session can
            // make InnerTube answer 400 INVALID_ARGUMENT for a request the
            // cookie session alone serves fine. Retry exactly once
            // cookie-only (SAPISIDHASH, no Bearer); executeOnce23 never
            // retries, so this cannot loop. Token-only sessions keep the
            // 400: dropping their only identity would silently sign out.
            if (first23.first == 400) {
                if (sess23.isNotEmpty() && first23.third.contains("INVALID_ARGUMENT"))
                    return executeOnce23(request, sess23, "").second
                return first23.second
            }
            val fresh23: String = try { onAuth401?.invoke() ?: "" } catch (_: Throwable) { "" }
            if (fresh23.isNotEmpty() && fresh23 != tok23)
                return executeOnce23(request, sess23, fresh23).second
            if (sess23.isNotEmpty())
                return executeOnce23(request, sess23, "").second
            return first23.second
        }

        private fun executeOnce23(request: Request, sessSnapIn23: String, tokSnapIn23: String): Triple<Int, Response, String> {
            var url = request.url()
            var code = 0
            var message = ""
            var headers: Map<String, List<String>> = emptyMap()
            var body = ""
            var method = request.httpMethod() // pass17: 301/302/303 POST becomes GET
            var sendData: ByteArray? = try { request.dataToSend() } catch (_: Throwable) { null }
            var last: HttpURLConnection? = null
            val anon = anonRetry.get() // anonymous retry: no session headers at all
            // 2026-12-19 deepfix: cookies/Bearer <redacted> to WEB-family clients only.
            // Injecting them into VISIONOS/ANDROID/IOS player requests (and
            // overriding that client's User-Agent with a Chrome UA below) makes
            // YouTube answer UNPLAYABLE for videos that play anonymously.
            // pass23 K#2 merge: gate the frozen snapshots passed in, so the
            // 401 refresh/retry in execute() cannot re-inject session headers
            // into a non-WEB or anonymous-retry request.
            val clientName = try {
                request.headers().entries.firstOrNull {
                    it.key.equals("X-YouTube-Client-Name", true)
                }?.value?.firstOrNull() ?: ""
            } catch (_: Throwable) { "" }
            val webFamily = clientName.isEmpty() || clientName in
                listOf("1", "2", "56", "57", "67", "WEB", "MWEB", "TVHTML5", "WEB_REMIX", "WEB_CREATOR")
            val sessSnap: String = if (anon || !webFamily) "" else sessSnapIn23 // pass23 frozen snapshot (pass20: one snapshot for all hops)
            val tokSnap: String = if (anon || !webFamily) "" else tokSnapIn23
            val reqUa = try {
                request.headers().entries.firstOrNull {
                    it.key.equals("User-Agent", true)
                }?.value?.firstOrNull() ?: ""
            } catch (_: Throwable) { "" }
            val deadline20 = System.currentTimeMillis() + 45000 // pass20: slow-drip held the thread forever
            val firstHost21 = try { java.net.URI(url).host?.lowercase() ?: "" } catch (_: Throwable) { "" } // pass21
            try {
                for (hop in 0 until 6) {
                    val remain21 = deadline20 - System.currentTimeMillis() // pass21: deadline was body-read only, slow hops held ~150s
                    if (remain21 <= 0) throw java.io.IOException("timeout")
                    val c = URL(url).openConnection() as HttpURLConnection
                    last = c
                    c.instanceFollowRedirects = false
                    c.connectTimeout = minOf(10_000L, remain21).toInt().coerceAtLeast(1000)
                    c.readTimeout = minOf(15_000L, remain21).toInt().coerceAtLeast(1000)
                    c.requestMethod = method // pass17
                    c.setRequestProperty("User-Agent", reqUa.ifEmpty { UA }) // deepfix: never override the client's own UA
                    c.setRequestProperty("Accept", "*/*")
                    c.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                    // identity = no gzip, so the body can be read as plain text
                    c.setRequestProperty("Accept-Encoding", "identity")
                    // Signed-in session (Step 4): cookies + SAPISIDHASH auth,
                    // only ever to youtube.com itself.
                    val sess = sessSnap // pass20
                    val tok = tokSnap
                    var bearerSet = false // pass17
                    val uri19 = try { java.net.URI(url) } catch (_: Throwable) { null } // pass19
                    val host19 = uri19?.host?.lowercase() ?: ""
                    val ytHttps = uri19?.scheme?.lowercase() == "https" && (host19 == "youtube.com" || host19.endsWith(".youtube.com")) // pass19: https downgrade sent session in plaintext
                    if (tok.isNotEmpty() && ytHttps && url.contains("/youtubei/v1/")) {
                        c.setRequestProperty("Authorization", "Bearer $tok"); bearerSet = true
                    }
                    if (sess.isNotEmpty()) {
                        if (ytHttps) {
                            c.setRequestProperty("Cookie", sess)
                            val parts = sess.split(";").map { it.trim() } // pass16: __Secure-*PAPISID variants
                            val sapisid = listOf("SAPISID=", "__Secure-3PAPISID=", "__Secure-1PAPISID=") // pass17 empty-value fallback
                                .firstNotNullOfOrNull { p -> parts.firstOrNull { it.startsWith(p) }?.substringAfter(p)?.ifEmpty { null } } ?: ""
                            if (sapisid.isNotEmpty() && !bearerSet) { // pass17: Bearer wins, same as innerTubePost
                                val ts = System.currentTimeMillis() / 1000
                                val hash = java.security.MessageDigest.getInstance("SHA-1")
                                    .digest("$ts $sapisid https://www.youtube.com".toByteArray())
                                    .joinToString("") { "%02x".format(it) }
                                c.setRequestProperty("Authorization", "SAPISIDHASH ${ts}_$hash")
                                c.setRequestProperty("X-Origin", "https://www.youtube.com")
                            }
                        }
                    }
                    val crossHost21 = host19.isNotEmpty() && firstHost21.isNotEmpty() && host19 != firstHost21 // pass21
                    try {
                        for ((k, vs) in request.headers()) {
                            if (crossHost21 && !k.equals("Accept", true) && !k.equals("Accept-Language", true)) continue // pass21: 307/308 cross-host resent body+headers
                            if (k.equals("User-Agent", true)) continue
                            // Force identity: if NewPipe asked for gzip, the body
                            // would arrive compressed and our plain-text read
                            // below would be garbage. Our own header above wins.
                            if (k.equals("Accept-Encoding", true)) continue
                            // pass16: setRequestProperty replaces — a NewPipe Cookie/Authorization
                            // header silently dropped the signed-in session mid-pagination
                            if ((k.equals("Cookie", true) || k.equals("Authorization", true)) &&
                                ((sess.isNotEmpty() || tok.isNotEmpty()) || !ytHttps)) continue // pass19: request auth never forwards cross-host or to http
                            c.setRequestProperty(k, vs.joinToString(", "))
                        }
                    } catch (_: Throwable) {
                    }
                    val data = sendData // pass17
                    if (data != null && data.isNotEmpty()) {
                        c.doOutput = true
                        c.outputStream.use { it.write(data) }
                    }
                    code = try {
                        c.responseCode
                    } catch (e: java.io.IOException) {
                        throw e
                    }
                    message = c.responseMessage ?: ""
                    headers = c.headerFields.filterKeys { it != null }
                    if (code in 301..308 && code != 304) {
                        if (hop == 5) throw java.io.IOException("Too many redirects") // pass17: was empty-body 3xx success
                        if (code == 301 || code == 302 || code == 303) { method = "GET"; sendData = null } // pass17
                        val loc = c.getHeaderField("Location") ?: throw java.io.IOException("Redirect without Location") // pass18
                        val prevUrl21 = url // pass21
                        url = try {
                            java.net.URI(url).resolve(loc).toString()
                        } catch (ex: Throwable) {
                            throw java.io.IOException("Bad redirect Location") // pass18
                        }
                        val nu21 = try { java.net.URI(url) } catch (_: Throwable) { null } // pass21
                        if (prevUrl21.startsWith("https://") && nu21?.scheme?.lowercase() != "https")
                            throw java.io.IOException("Redirect downgrade refused") // pass21
                        if ((nu21?.host?.lowercase() ?: "") != firstHost21) sendData = null // pass21: body never crosses host
                        try {
                            c.disconnect()
                        } catch (_: Throwable) {
                        }
                        continue
                    }
                    var stream = if (code in 200..299) c.inputStream else c.errorStream
                    if (stream != null && (c.contentEncoding ?: "").contains("gzip", true)) // pass17
                        stream = java.util.zip.GZIPInputStream(stream)
                    if (stream != null) {
                        try {
                            val out = ByteArrayOutputStream()
                            val buf = ByteArray(16 * 1024)
                            var total = 0
                            // 8 MB cap: YouTube's player JSON is usually well under
                            // 1 MB, but a truncated body fails extraction outright
                            // while 8 MB in memory costs nothing on a modern phone.
                            while (true) {
                                if (System.currentTimeMillis() > deadline20) throw java.io.IOException("timeout") // pass20
                                val n = stream.read(buf)
                                if (n < 0) break
                                total += n
                                if (total > 8_000_000) throw java.io.IOException("YouTube response too large") // pass17: silent truncation blamed extractor
                                out.write(buf, 0, n)
                            }
                            body = try {
                                String(out.toByteArray(), Charsets.UTF_8)
                            } catch (_: Throwable) {
                                ""
                            }
                        } finally {
                            try {
                                stream.close()
                            } catch (_: Throwable) {
                            }
                        }
                    }
                    break
                }
            } finally {
                try {
                    last?.disconnect()
                } catch (_: Throwable) {
                }
            }
            return Triple(code, Response(code, message, headers, body, url), body) // pass23 K#2 + 400 body
        }
    }
}
