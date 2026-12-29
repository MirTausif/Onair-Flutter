package com.onair.tv

import android.net.Uri
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import java.io.IOException
import org.schabi.newpipe.extractor.ServiceList
import org.schabi.newpipe.extractor.playlist.PlaylistInfo

/** Old app's YouTube engine (NewPipe) for the Flutter side. Blocking calls. */
object YouTubeNative {
    fun streams(id: String): List<Map<String, String>> {
        YouTubeExtractor.init()
        val v = YouTubeExtractor.extract("https://www.youtube.com/watch?v=$id")
        val out = ArrayList<Map<String, String>>()
        val hls = v.hlsUrl
        if (v.isLive && hls.isNotBlank()) return listOf(mapOf("url" to hls, "label" to "Auto"))
        val audio = v.audios.firstOrNull()?.url
        if (audio != null) {
            val h264 = v.adaptive.filter { it.codec.startsWith("avc1") }
            (if (h264.isEmpty()) v.adaptive else h264)
                .filter { it.height <= 1080 }
                .distinctBy { it.height }
                .forEach { out.add(mapOf("url" to it.url, "label" to "${it.height}p", "audioUrl" to audio)) }
        }
        v.streams.forEach { out.add(mapOf("url" to it.url, "label" to it.label)) }
        if (out.isEmpty() && hls.isNotBlank()) out.add(mapOf("url" to hls, "label" to "Auto"))
        return out
    }

    fun playlist(listId: String): List<Map<String, String>> {
        YouTubeExtractor.init()
        val yt = ServiceList.YouTube
        val url = "https://www.youtube.com/playlist?list=$listId"
        val info = PlaylistInfo.getInfo(yt, url)
        val out = ArrayList<Map<String, String>>()
        val seen = HashSet<String>()
        fun add(link: String, title: String) {
            val id = YouTubeExtractor.videoIdOf(link) ?: return
            if (seen.add(id)) out.add(mapOf("videoId" to id, "title" to title))
        }
        info.relatedItems.forEach { add(it.url, it.name ?: "") }
        var next = info.nextPage
        var guard = 0
        while (next != null && out.size < 600 && guard++ < 12) {
            val page = try { PlaylistInfo.getMoreItems(yt, url, next) } catch (_: Throwable) { break }
            page.items.forEach { add(it.url, it.name ?: "") }
            next = page.nextPage
        }
        return out
    }
}

/** YouTube video servers only: read in ranges, like the old app. */
internal class YouTubeRangeDataSource(
    private val plain: DataSource,
    private val chunked: DataSource = ChunkedHttpDataSource(plain)
) : DataSource {
    private var active: DataSource = plain
    override fun addTransferListener(transferListener: TransferListener) {
        plain.addTransferListener(transferListener)
    }
    override fun open(dataSpec: DataSpec): Long {
        val u = dataSpec.uri
        active = if (u.host?.endsWith(".googlevideo.com") == true && u.path == "/videoplayback")
            chunked else plain
        return active.open(dataSpec)
    }
    override fun read(buffer: ByteArray, offset: Int, length: Int): Int = active.read(buffer, offset, length)
    override fun getUri(): Uri? = active.uri
    override fun getResponseHeaders(): Map<String, List<String>> = plain.responseHeaders
    override fun close() = active.close()
}

private class ChunkedHttpDataSource(private val upstream: DataSource) : DataSource {
    private var spec: DataSpec? = null
    private var totalLength = -1L   // bytes from spec.position to end, -1 unknown
    private var chunkLeft = 0L      // bytes left in the open chunk
    private var readSoFar = 0L      // bytes delivered for this spec
    private var chunkOpen = false
    private var chunkRead = 0L      // bytes delivered from the open chunk
    private var closed = true       // double close must not re-notify transfer end

    override fun addTransferListener(transferListener: TransferListener) {
        upstream.addTransferListener(transferListener)
    }

    @Throws(IOException::class)
    override fun open(dataSpec: DataSpec): Long {
        spec = dataSpec
        closed = false
        readSoFar = 0L
        totalLength = dataSpec.length
        openChunk()
        return totalLength
    }

    @Throws(IOException::class)
    private fun openChunk() {
        val s = spec ?: throw IOException("chunked source not open")
        val want = when {
            totalLength >= 0 -> minOf(CHUNK, totalLength - readSoFar)
            else -> CHUNK
        }
        if (want <= 0) { chunkLeft = 0L; chunkOpen = false; return }
        val sub = s.buildUpon()
            .setPosition(s.position + readSoFar)
            .setLength(want)
            .build()
        val got = try {
            upstream.open(sub)
        } catch (e: HttpDataSource.InvalidResponseCodeException) {
            // 416 at a position past the end, with the total still
            // unknown (file size was an exact chunk multiple, or the
            // server never gave a length): that IS the end of file,
            // not a playback error to step down over.
            if (e.responseCode == 416 && totalLength < 0 && readSoFar > 0) {
                totalLength = readSoFar
                chunkLeft = 0L
                chunkOpen = false
                return
            }
            throw e
        }
        chunkOpen = true
        chunkRead = 0L
        if (got == 0L) {
            // A zero-length chunk is never progress: at the start it is
            // a failure (returning -1 here would fake a clean EOF and
            // truncate the video silently); after bytes flowed with an
            // unknown total it is the end of file.
            try { upstream.close() } catch (_: Throwable) {}
            chunkOpen = false
            chunkLeft = 0L
            if (totalLength < 0 && readSoFar > 0) { totalLength = readSoFar; return }
            throw IOException("empty chunk at " + readSoFar)
        }
        // Server may return less than asked (end of file): trust it.
        chunkLeft = if (got >= 0) minOf(got, want) else want
        if (totalLength < 0 && got in 1 until want) {
            // Short chunk with unknown length = whole remainder.
            totalLength = readSoFar + got
        }
    }

    @Throws(IOException::class)
    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (totalLength >= 0 && readSoFar >= totalLength) return -1
        if (!chunkOpen || chunkLeft <= 0) {
            if (chunkOpen) { try { upstream.close() } catch (_: Throwable) {}; chunkOpen = false }
            openChunk()
            if (chunkLeft <= 0) return -1
        }
        val n = upstream.read(buffer, offset, minOf(length.toLong(), chunkLeft).toInt())
        if (n == -1) {
            // Chunk ended early (server closed): treat as end of this
            // chunk and let the next read open the following range,
            // unless the known total says we are really done. With an
            // unknown total the following range either continues the
            // file or answers 416, which openChunk turns into EOF.
            chunkLeft = 0L
            if (totalLength >= 0 && readSoFar >= totalLength) return -1
            // A chunk that delivered nothing and already ended would loop
            // forever reopening the same range: fail instead, the player
            // error path steps down / reports honestly.
            if (chunkRead == 0L) throw IOException("empty chunk at " + readSoFar)
            return read(buffer, offset, length)
        }
        readSoFar += n
        chunkLeft -= n
        chunkRead += n
        return n
    }

    override fun getUri(): Uri? = upstream.uri

    @Throws(IOException::class)
    override fun close() {
        if (closed) return
        closed = true
        spec = null
        chunkOpen = false
        chunkLeft = 0L
        upstream.close()
    }

    companion object {
        // Old app temp cache read googlevideo in 256 KB ranges;
        // 10 MB range opens are answered BAD_HTTP_STATUS by the
        // CDN for these client-issued URLs (DramaRush phone
        // 9bec077). 1 MB ranges stay under that ceiling without
        // an open per 256 KB during playback.
        private const val CHUNK = 1L * 1024 * 1024
    }
}
