package com.onair.tv

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import android.graphics.Color
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Matrix
import android.graphics.Paint
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheWriter
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

class MainActivity : FlutterActivity() {
    private val ytExec = java.util.concurrent.Executors.newFixedThreadPool(4)
    private var chat: Chat? = null
    private var fileText: String? = null
    private var fileResult: MethodChannel.Result? = null
    private val saveRequest = 7301
    private var openResult: MethodChannel.Result? = null
    // MANGAi image upload + voice (Ruposh 2026-12-28)
    private var pickResult: MethodChannel.Result? = null
    private var pickCameraUri: android.net.Uri? = null
    private var speechResult: MethodChannel.Result? = null

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == Chat.REQUEST) chat?.onResult(data, resultCode)
        if (requestCode == 7302) {
            val done = openResult
            openResult = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null)
                try { done?.success(null) } catch (e: Exception) { }
            else Thread {
                // 16 MB cap (above the 8 MB community image limit and
                // any sane M3U): the picker is */*, so an uncapped copy
                // let a rejected multi-GB pick fill app storage forever.
                // Overflow/error deletes the partial copy.
                val path = try {
                    val f = java.io.File(filesDir, "pl_${System.currentTimeMillis()}.m3u")
                    var ok = true
                    try {
                        val input = contentResolver.openInputStream(uri)
                            ?: throw java.io.IOException("no stream")
                        input.use { i ->
                            f.outputStream().use { o ->
                                val buf = ByteArray(64 * 1024)
                                var total = 0L
                                while (true) {
                                    val n = i.read(buf)
                                    if (n < 0) break
                                    total += n
                                    if (total > 16L * 1024 * 1024) { ok = false; break }
                                    o.write(buf, 0, n)
                                }
                            }
                        }
                    } catch (e: Exception) { ok = false }
                    if (ok) f.absolutePath else { f.delete(); null }
                } catch (e: Exception) { null }
                // Engine may be gone by now: a late reply must not throw.
                runOnUiThread { try { done?.success(path) } catch (e: Exception) { } }
            }.start()
        }
        if (requestCode == 7313 || requestCode == 7314) {
            // MANGAi gallery (7313) / camera (7314): decode,
            // downscale max 1568px, JPEG bytes back to Dart.
            val done = pickResult; pickResult = null
            val camUri = pickCameraUri; pickCameraUri = null
            val uri = if (requestCode == 7314) camUri else data?.data
            if (resultCode != RESULT_OK || uri == null) {
                if (camUri != null) try {
                    contentResolver.delete(camUri, null, null)
                } catch (e: Exception) { }
                try { done?.success(null) } catch (e: Exception) { }
            } else Thread {
                val out = try { mangAiImageBytes(uri) }
                    catch (e: Exception) { null }
                if (requestCode == 7314) try {
                    contentResolver.delete(uri, null, null)
                } catch (e: Exception) { }
                runOnUiThread {
                    try { done?.success(out) } catch (e: Exception) { }
                }
            }.start()
        }
        if (requestCode == 7315) {
            val done = speechResult; speechResult = null
            val said = if (resultCode == RESULT_OK) data
                ?.getStringArrayListExtra(
                    android.speech.RecognizerIntent.EXTRA_RESULTS)
                ?.firstOrNull() else null
            try { done?.success(said) } catch (e: Exception) { }
        }
        if (requestCode == saveRequest) {
            val uri = data?.data
            // Capture + clear first: writing a large merged playlist
            // on the main thread ANR'd, and a second saveFile call
            // during the write must not see the stale pending result.
            val done = fileResult; val text = fileText ?: ""
            fileResult = null; fileText = null
            if (resultCode != RESULT_OK || uri == null) {
                try { done?.success(false) } catch (e: Exception) { }
            } else Thread {
                val saved = try {
                    contentResolver.openOutputStream(uri)?.use {
                        it.write(text.toByteArray()); true
                    } ?: false
                } catch (e: Exception) { false }
                runOnUiThread { try { done?.success(saved) } catch (e: Exception) { } }
            }.start()
        }
    }

    // MANGAi: read picked/captured image, honour EXIF rotation,
    // downscale to max 1568px, return {bytes: JPEG, name}.
    private fun mangAiImageBytes(uri: android.net.Uri): Map<String, Any>? {
        val name = try {
            var n: String? = null
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                val i = c.getColumnIndex(
                    android.provider.OpenableColumns.DISPLAY_NAME)
                if (i >= 0 && c.moveToFirst()) n = c.getString(i)
            }
            n
        } catch (e: Exception) { null } ?: "manga_image.jpg"
        val bounds = android.graphics.BitmapFactory.Options()
            .apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use {
            android.graphics.BitmapFactory.decodeStream(it, null, bounds)
        } ?: return null
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= 1568 ||
            bounds.outHeight / (sample * 2) >= 1568) sample *= 2
        var bmp = contentResolver.openInputStream(uri)?.use {
            android.graphics.BitmapFactory.decodeStream(it, null,
                android.graphics.BitmapFactory.Options()
                    .apply { inSampleSize = sample })
        } ?: return null
        try {
            val exif = contentResolver.openInputStream(uri)?.use {
                android.media.ExifInterface(it)
            }
            val rot = when (exif?.getAttributeInt(
                android.media.ExifInterface.TAG_ORIENTATION,
                android.media.ExifInterface.ORIENTATION_NORMAL)) {
                android.media.ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                android.media.ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                android.media.ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                else -> 0f
            }
            if (rot != 0f) {
                val m = Matrix(); m.postRotate(rot)
                bmp = android.graphics.Bitmap.createBitmap(
                    bmp, 0, 0, bmp.width, bmp.height, m, true)
            }
        } catch (e: Exception) { }
        val scale = minOf(1f, 1568f / maxOf(bmp.width, bmp.height))
        if (scale < 1f) bmp = android.graphics.Bitmap.createScaledBitmap(
            bmp, (bmp.width * scale).toInt().coerceAtLeast(1),
            (bmp.height * scale).toInt().coerceAtLeast(1), true)
        val out = java.io.ByteArrayOutputStream()
        if (!bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG,
                87, out)) return null
        val bytes = out.toByteArray()
        if (bytes.isEmpty() || bytes.size > 4 * 1024 * 1024) return null
        return mapOf("bytes" to bytes, "name" to name)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val prefs = getSharedPreferences("onair", Context.MODE_PRIVATE)
        Downloads.setup(this)
        // Inline reel player (86/92): ExoPlayer platform view, no new
        // .kt file, so the existing workflow cp list already covers it.
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "onair/inline",
            InlineVideoFactory(flutterEngine.dartExecutor.binaryMessenger, this))
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "onair")
        // Engine recreated: the old Chat's Firestore listener would
        // otherwise keep invoking the dead channel forever.
        chat?.cancelSignIn()
        chat?.stop()
        val c = Chat(this, channel).also { chat = it }
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "ytExtract", "ytPlaylist" -> {
                        val id = call.argument<String>("id") ?: ""
                        val list = call.method == "ytPlaylist"
                        ytExec.execute {
                            val out = try {
                                if (list) YouTubeNative.playlist(id) else YouTubeNative.streams(id)
                            } catch (_: Throwable) { emptyList() }
                            runOnUiThread { result.success(out) }
                        }
                    }
                    // JAV Shorts preload (Ruposh 2026-12-24): warm
                    // the reel disk cache with the next reels so a
                    // swipe plays at once instead of buffering.
                    // FPS meter: what blocked the main thread.
                    "freezeInfo" -> {
                        FreezeWatch.start()
                        result.success(FreezeWatch.report())
                    }
                    "freezeStop" -> { FreezeWatch.stop(); result.success(null) }
                    "reelPreload" -> {
                        val urls = (call.argument<List<*>>("urls") ?: emptyList<Any>())
                            .map { it as? String ?: "" }
                        if (call.argument<Boolean>("window") == true) {
                            // Exclusive reels window: next 5 in
                            // order, each with its own referer;
                            // supersedes the previous window
                            // (empty list = cancel all).
                            val refs = (call.argument<List<*>>("referers")
                                ?: emptyList<Any>())
                                .map { it as? String ?: "" }
                            ReelCache.preloadWindow(this,
                                urls.zip(refs).filter {
                                    it.first.startsWith("http")
                                }.take(5))
                        } else {
                            ReelCache.preload(this,
                                urls.filter { it.startsWith("http") }
                                    .take(4),
                                call.argument<String>("referer") ?: "")
                        }
                        result.success(null)
                    }
                    // getString throws ClassCastException on a key the
                    // native side stored as Int/Long (playerRestore*);
                    // a Dart read of such a key must reply, not crash.
                    "get" -> result.success(call.argument<String>("key")
                        ?.let { try { prefs.getString(it, null) }
                                catch (e: Exception) { null } })
                    "set" -> {
                        // A null key threw inside getString/putString
                        // and killed the handler instead of replying.
                        call.argument<String>("key")?.let {
                            prefs.edit().putString(it, call.argument<String>("value")).apply()
                        }
                        result.success(null)
                    }
                    // Clear-all: wipe whole pref files so dynamic keys
                    // (mangaPage:*, mangaOcr:*, chat name_*) and browser
                    // history/bookmarks cannot survive the wipe; sign
                    // the chat account out too (dialog promises token
                    // removal). Download records/files are left alone:
                    // deleting user files silently would be worse.
                    "clearPrefs" -> {
                        prefs.edit().clear().apply()
                        getSharedPreferences("browser", Context.MODE_PRIVATE)
                            .edit().clear().apply()
                        c.signOut()
                        result.success(null)
                    }
                    "chatStart" -> { c.init(); c.start(); result.success(null) }
                    "chatStop" -> { c.stop(); result.success(null) }
                    // Replies when the picker/Firebase flow finishes
                    // ({ok, code, ...userState}); quiet=true (login /
                    // profile) suppresses the Bangla chatError push,
                    // Dart localizes the code instead.
                    "chatSignIn" -> c.signIn(result,
                        call.argument<Boolean>("quiet") == true)
                    "chatSignInCancel" -> { c.cancelSignIn(); result.success(null) }
                    "chatUserState" -> result.success(c.userState())
                    "chatSignOut" -> { c.signOut(); result.success(null) }
                    "chatSend" -> { call.argument<String>("value")?.let { c.send(it) }; result.success(null) }
                    "chatRename" -> { call.argument<String>("value")?.let { c.rename(it) }; result.success(null) }
                    "chatDelete" -> { call.argument<String>("value")?.let { c.delete(it) }; result.success(null) }
                    "chatToken" -> c.token(result)
                    "appCheckToken" -> c.appCheckToken(result)
                    "chatReport" -> c.report(call.argument<String>("value") ?: "", result)
                    "chatDeleteAccount" -> c.deleteAccount(result)
                    "chatPoll" -> c.poll(
                        call.argument<String>("question") ?: "",
                        call.argument<String>("options") ?: "[]", result)
                    "chatPollVote" -> c.pollVote(
                        call.argument<String>("id") ?: "",
                        call.argument<Int>("index") ?: -1, result)
                    "chatPin" -> c.pin(
                        call.argument<String>("id") ?: "",
                        call.argument<String>("name") ?: "",
                        call.argument<String>("text") ?: "",
                        call.argument<Boolean>("on") == true, result)
                    "chatBan" -> c.ban(
                        call.argument<String>("uid") ?: "",
                        call.argument<String>("name") ?: "",
                        call.argument<Int>("minutes") ?: 0, result)
                    "sharedSitesStart" -> { c.sharedSitesStart(); result.success(null) }
                    "sharedSitesAdd" -> c.sharedSitesAdd(
                        call.argument<String>("value") ?: "[]", result)
                    "sharedSitesDel" -> c.sharedSitesDel(
                        call.argument<String>("value") ?: "", result)
                    "hidesStart" -> { c.hidesStart(); result.success(null) }
                    "hidesSet" -> c.hidesSet(
                        call.argument<String>("value") ?: "[]", result)
                    "hidesDel" -> c.hidesDel(
                        call.argument<String>("value") ?: "[]", result)
                    "appStatsPing" -> {
                        c.appStatsPing(call.argument<String>("value") ?: "{}")
                        result.success(null)
                    }
                    "appStatsLoad" -> c.appStatsLoad(result)
                    "adultPinLoad" -> c.adultPinLoad(result)
                    "adultPinSave" -> c.adultPinSave(
                        call.argument<String>("value") ?: "{}", result)
                    "exclusiveMarksLoad" -> c.exclusiveMarksLoad(result)
                    "exclusiveMarksSave" -> c.exclusiveMarksSave(
                        call.argument<String>("value") ?: "{}", result)
                    "chatAdmin" -> result.success(c.adminVerified())
                    "update" -> c.latest(result)
                    "updatePublish" -> c.publishUpdate(
                        call.argument<String>("value") ?: "{}", result)
                    "shows" -> c.shows(result)
                    "showSave" -> {
                        val data = call.arguments<Map<String, Any>>()
                        if (data == null) result.error("shows", "bad data", null)
                        else c.showSave(data, result)
                    }
                    "showDelete" -> {
                        val id = call.argument<String>("id")
                        if (id.isNullOrBlank()) result.error("shows", "bad id", null)
                        else c.showDelete(id, result)
                    }
                    "openLink" -> {
                        // Null/malformed/no-browser must not crash the
                        // update check; https with a real host only.
                        // Replies true only when a browser really opened.
                        val link = try {
                            android.net.Uri.parse(call.argument<String>("value") ?: "")
                        } catch (e: Exception) { null }
                        var opened = false
                        if (link != null && link.scheme == "https" &&
                            !link.host.isNullOrEmpty()) {
                            try {
                                startActivity(Intent(Intent.ACTION_VIEW, link))
                                opened = true
                            } catch (e: Exception) { /* no browser app */ }
                        }
                        result.success(opened)
                    }
                    "openChrome" -> {
                        // Google Lens (photo viewer): external Chrome,
                        // never the in-app WebView (old openApp). Chrome
                        // package first, default browser as fallback;
                        // https with a real host only, reply is honest.
                        val link = try {
                            android.net.Uri.parse(call.argument<String>("value") ?: "")
                        } catch (e: Exception) { null }
                        var opened = false
                        if (link != null && link.scheme == "https" &&
                            !link.host.isNullOrEmpty()) {
                            try {
                                startActivity(Intent(Intent.ACTION_VIEW, link)
                                    .setPackage("com.android.chrome")
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                opened = true
                            } catch (e: Exception) {
                                try {
                                    startActivity(Intent(Intent.ACTION_VIEW, link)
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    opened = true
                                } catch (e2: Exception) { /* no browser app */ }
                            }
                        }
                        result.success(opened)
                    }
                    "openApp" -> {
                        // Cast social links (old openApp): open the
                        // phone's own social app directly, pinned by
                        // package, so Instagram/X/Facebook/TikTok/
                        // YouTube/IMDb profiles do not land in Chrome
                        // first. Browser only when that app is absent.
                        val link = try {
                            android.net.Uri.parse(call.argument<String>("value") ?: "")
                        } catch (e: Exception) { null }
                        var opened = false
                        if (link != null &&
                            (link.scheme == "https" || link.scheme == "http") &&
                            !link.host.isNullOrEmpty()) {
                            val host = (link.host ?: "").lowercase()
                                .removePrefix("www.").removePrefix("m.")
                            val pkg = when (host) {
                                "instagram.com" -> "com.instagram.android"
                                "twitter.com", "x.com" -> "com.twitter.android"
                                "facebook.com", "fb.com" -> "com.facebook.katana"
                                "tiktok.com" -> "com.zhiliaoapp.musically"
                                "youtube.com", "youtu.be" ->
                                    "com.google.android.youtube"
                                "imdb.com" -> "com.imdb.mobile"
                                else -> null
                            }
                            if (pkg != null) {
                                try {
                                    startActivity(Intent(Intent.ACTION_VIEW, link)
                                        .setPackage(pkg)
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    opened = true
                                } catch (e: Exception) {
                                    // App not installed: browser below.
                                }
                            }
                            if (!opened) {
                                try {
                                    startActivity(Intent(Intent.ACTION_VIEW, link)
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    opened = true
                                } catch (e: Exception) { /* no browser app */ }
                            }
                        }
                        result.success(opened)
                    }
                    // Mini player page open = screen stays on,
                    // automatic, no toggle (Ruposh 2026-12-25).
                    // Dart refcounts stacked mini pages and
                    // sends on=false when the last one closes
                    // or is covered, so other pages sleep
                    // normally again.
                    "keepScreenOn" -> {
                        if (call.argument<Boolean>("on") == true)
                            window.addFlags(
                                WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        else
                            window.clearFlags(
                                WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(null)
                    }
                    // Photo viewer auto-rotate: FULL_SENSOR
                    // turns with the phone even under the
                    // system rotation lock; close restores
                    // the app's portrait lock.
                    "photoAutoRotate" -> {
                        requestedOrientation =
                            if (call.argument<Boolean>("on") == true)
                                android.content.pm.ActivityInfo
                                    .SCREEN_ORIENTATION_FULL_SENSOR
                            else
                                android.content.pm.ActivityInfo
                                    .SCREEN_ORIENTATION_PORTRAIT
                        result.success(null)
                    }
                    "filesDir" -> result.success(filesDir.absolutePath)
                    "netType" -> result.success(netType())
                    "storage" -> Thread {
                        val total = try {
                            dataDir.walkTopDown().filter { it.isFile }.map { it.length() }.sum()
                        } catch (e: Exception) { 0L }
                        runOnUiThread { try { result.success(total) } catch (e: Exception) { } }
                    }.start()
                    "pickImage" -> {
                        // MANGAi upload: gallery document picker or
                        // camera capture into a MediaStore row (no
                        // permission, no FileProvider needed).
                        if (pickResult != null) result.success(null)
                        else try {
                            if (call.argument<Boolean>("camera") == true) {
                                val values = android.content.ContentValues()
                                values.put(
                                    android.provider.MediaStore.Images.Media.DISPLAY_NAME,
                                    "mangai_${System.currentTimeMillis()}.jpg")
                                values.put(
                                    android.provider.MediaStore.Images.Media.MIME_TYPE,
                                    "image/jpeg")
                                val uri = contentResolver.insert(
                                    android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                                    values)
                                if (uri == null) result.success(null)
                                else {
                                    pickCameraUri = uri
                                    pickResult = result
                                    startActivityForResult(
                                        Intent(android.provider.MediaStore.ACTION_IMAGE_CAPTURE)
                                            .putExtra(
                                                android.provider.MediaStore.EXTRA_OUTPUT,
                                                uri), 7314)
                                }
                            } else {
                                pickResult = result
                                startActivityForResult(
                                    Intent(Intent.ACTION_OPEN_DOCUMENT)
                                        .addCategory(Intent.CATEGORY_OPENABLE)
                                        .setType("image/*"), 7313)
                            }
                        } catch (e: Exception) {
                            pickResult = null
                            pickCameraUri = null
                            result.success(null)
                        }
                    }
                    "ocrJpeg" -> {
                        // Manga translate retry payload: decode page
                        // bytes, cap longest side 2048px, JPEG q87.
                        val raw = call.argument<ByteArray>("bytes")
                        if (raw == null || raw.isEmpty()) result.success(null)
                        else Thread {
                            val out = try {
                                var bmp = android.graphics.BitmapFactory
                                    .decodeByteArray(raw, 0, raw.size)
                                if (bmp == null) null else {
                                    val scale = minOf(1f, 2048f /
                                        maxOf(bmp.width, bmp.height))
                                    if (scale < 1f) bmp =
                                        android.graphics.Bitmap
                                            .createScaledBitmap(bmp,
                                                (bmp.width * scale).toInt()
                                                    .coerceAtLeast(1),
                                                (bmp.height * scale).toInt()
                                                    .coerceAtLeast(1), true)
                                    val os = java.io.ByteArrayOutputStream()
                                    if (bmp.compress(
                                            android.graphics.Bitmap
                                                .CompressFormat.JPEG, 87, os))
                                        os.toByteArray() else null
                                }
                            } catch (e: Exception) { null }
                            runOnUiThread {
                                try { result.success(out) }
                                catch (e: Exception) { }
                            }
                        }.start()
                    }
                    "speechText" -> {
                        // MANGAi voice: system recognizer UI, the
                        // app itself needs no mic permission.
                        if (speechResult != null) result.success(null)
                        else try {
                            speechResult = result
                            startActivityForResult(
                                Intent(android.speech.RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                                    .putExtra(
                                        android.speech.RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                                        android.speech.RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                                    .putExtra(
                                        android.speech.RecognizerIntent.EXTRA_LANGUAGE,
                                        "bn-BD")
                                    .putExtra(
                                        android.speech.RecognizerIntent.EXTRA_PROMPT,
                                        "MANGAi-কে বলো"), 7315)
                        } catch (e: Exception) {
                            speechResult = null
                            result.success(null)
                        }
                    }
                    "openFile" -> {
                        if (openResult != null) result.success(null)
                        else {
                            openResult = result
                            try {
                                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT)
                                    .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), 7302)
                            } catch (e: Exception) {
                                // No documents provider: complete the
                                // Dart future instead of crashing.
                                openResult = null
                                result.success(null)
                            }
                        }
                    }
                    "saveFile" -> {
                        if (fileResult != null) result.success(false)
                        else {
                            fileText = call.argument<String>("value")
                            fileResult = result
                            try {
                                startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                                    .addCategory(Intent.CATEGORY_OPENABLE)
                                    .setType("audio/x-mpegurl")
                                    .putExtra(Intent.EXTRA_TITLE, "Onair-merged.m3u"), saveRequest)
                            } catch (e: Exception) {
                                fileResult = null
                                fileText = null
                                result.success(false)
                            }
                        }
                    }
                    "browse" -> {
                        // Explicit start still throws if the built
                        // manifest lost BrowserActivity (workflow sed
                        // drift): toast + reply, never crash the tap.
                        try {
                        startActivity(Intent(this, BrowserActivity::class.java)
                            .putExtra("url", call.argument<String>("url"))
                            .putExtra("hideBar", call.argument<Boolean>("hideBar") ?: false)
                            .putExtra("undercover", call.argument<Boolean>("undercover") ?: false)
                            .putExtra("returnToCaller", call.argument<Boolean>("returnToCaller") ?: false)
                            .putExtra("verifyAutoClose", call.argument<Boolean>("verifyAutoClose") ?: false)
                            .putExtra("autoPlay", call.argument<Boolean>("autoPlay") ?: false)
                            .putExtra("title", call.argument<String>("title") ?: ""))
                        } catch (e: Exception) {
                            android.widget.Toast.makeText(this,
                                "Browser খোলা যায়নি",
                                android.widget.Toast.LENGTH_SHORT).show()
                        }
                        result.success(null)
                    }
                    "downloads" -> {
                        try {
                            startActivity(Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS))
                        } catch (e: Exception) { /* no downloads app */ }
                        result.success(null)
                    }
                    "dlList" -> result.success(Downloads.list().map { i ->
                        mapOf("id" to i.id, "url" to i.url, "name" to i.name,
                            "ext" to i.ext, "state" to i.state.name,
                            "total" to i.total, "done" to i.done,
                            "speed" to i.speed, "error" to i.error,
                            "out" to i.outUri, "progress" to i.progress().toDouble())
                    })
                    "dlAdd" -> dlAdd(call, result)
                    "dlAction" -> {
                        val id = call.argument<Number>("id")?.toLong() ?: 0L
                        when (call.argument<String>("action")) {
                            "pause" -> Downloads.pause(id)
                            "resume" -> Downloads.start(id)
                            "remove" -> Downloads.remove(id, false)
                            "clearFinished" -> Downloads.clearFinished()
                            "pauseAll" -> Downloads.pauseAll()
                            "startAll" -> Downloads.startAll()
                        }
                        result.success(null)
                    }
                    "play" -> {
                        val intent = Intent(this, PlayerActivity::class.java)
                            .putStringArrayListExtra("urls",
                                ArrayList(call.argument<List<String>>("urls") ?: emptyList()))
                            .putStringArrayListExtra("names",
                                ArrayList(call.argument<List<String>>("names") ?: emptyList()))
                            .putExtra("index", call.argument<Int>("index") ?: 0)
                            .putExtra("shorts", call.argument<Boolean>("shorts") ?: false)
                            .putExtra("maxFallbacks",
                                call.argument<Int>("maxFallbacks") ?: -1)
                            .putExtra("startMs",
                                // Exact ms (mini -> main handoff)
                                // wins; else startSec. Cap at 12h:
                                // a bogus huge value overflowed /
                                // sought past any real stream (46).
                                (call.argument<Number>("startMs")?.toLong()
                                    ?.takeIf { it > 0L }
                                    ?: ((call.argument<Number>("startSec")
                                        ?.toLong() ?: 0L)
                                        .coerceIn(0L, 43_200L)) * 1000L)
                                    .coerceIn(0L, 43_200_000L))
                            // Mini player expand: adopt the mini's
                            // own ExoPlayer (SharedMiniPlayer), so
                            // fullscreen never reloads/rebuffers.
                            .putExtra("shared",
                                call.argument<Boolean>("shared") ?: false)
                            .putExtra("referer", call.argument<String>("referer"))
                            .putStringArrayListExtra("referers",
                                ArrayList(call.argument<List<String>>("referers")
                                    ?: emptyList()))
                            .putStringArrayListExtra("metas",
                                ArrayList(call.argument<List<String>>("metas")
                                    ?: emptyList()))
                            .putStringArrayListExtra("subs",
                                ArrayList(call.argument<List<String>>("subs")
                                    ?: emptyList()))
                            // Adaptive YouTube rows: separate audio
                            // track per queue item (PlayerActivity
                            // merges it; absent = muxed/HLS as before).
                            .putStringArrayListExtra("audioUrls",
                                ArrayList(call.argument<List<String>>("audioUrls")
                                    ?: emptyList()))
                            // OnairTV in-player overlay identity
                            // (old gbShowOv/javShowOv): channel id,
                            // logo PNG base64, per-item title/credit.
                            // Absent = no overlay, player as before.
                            .putExtra("overlay",
                                call.argument<String>("overlay"))
                            .putExtra("overlayLogo",
                                call.argument<String>("overlayLogo"))
                            .putExtra("epSeason",
                                call.argument<Int>("epSeason") ?: 0)
                            .putExtra("epEpisode",
                                call.argument<Int>("epEpisode") ?: 0)
                            .putExtra("epTotal",
                                call.argument<Int>("epTotal") ?: 0)
                            .putIntegerArrayListExtra("epSeasons",
                                ArrayList(call.argument<List<Int>>("epSeasons")
                                    ?: emptyList()))
                            .putStringArrayListExtra("overlayTitles",
                                ArrayList(call.argument<List<String>>("overlayTitles")
                                    ?: emptyList()))
                            .putStringArrayListExtra("overlayCredits",
                                ArrayList(call.argument<List<String>>("overlayCredits")
                                    ?: emptyList()))
                        call.argument<Map<String, String>>("headers")?.let {
                            intent.putExtra("headers", HashMap(it))
                        }
                        // Same manifest-drift guard as browse:
                        // Kick/YouTube/Show play taps must not crash
                        // if PlayerActivity is missing from the
                        // built manifest; the Dart future completes.
                        var launched = true
                        try {
                            startActivity(intent)
                        } catch (e: Exception) {
                            launched = false
                            // Expand failed: give the shared player
                            // its mini texture back, never black.
                            SharedMiniPlayer.restoreToMini()
                            android.widget.Toast.makeText(this,
                                "Player খোলা যায়নি",
                                android.widget.Toast.LENGTH_SHORT).show()
                        }
                        result.success(launched)
                    }
                    "httpText" -> httpText(call, result)
                    "httpBytes" -> httpBytes(call, result)
                    "mitakuImage" -> mitakuImage(call, result)
                    "savePhotoBytes" -> savePhotoBytes(call, result)
                    "hiddenPage" -> hiddenPage(call, result)
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Probe first (old engine), then start. A landing page (HTML) is
     * refused honestly — the user opens it in the browser instead of
     * saving a web page renamed .mp4. Direct file + HLS only.
     */
    private fun dlAdd(call: io.flutter.plugin.common.MethodCall,
                      result: MethodChannel.Result) {
        val url = (call.argument<String>("url") ?: "").trim().take(8192)
        val name = (call.argument<String>("name") ?: "").trim().take(300)
        val wantExt = (call.argument<String>("ext") ?: "").lowercase().take(10)
        val ref = (call.argument<String>("referer") ?: "").take(4096)
        if (!url.startsWith("http://", true) &&
            !url.startsWith("https://", true)) {
            result.success(mapOf("ok" to false, "error" to "সরাসরি download link নয়"))
            return
        }
        if (Downloads.list().any { it.url == url &&
                it.state != DlState.DONE && it.state != DlState.FAILED }) {
            result.success(mapOf("ok" to true, "error" to "আগেই download হচ্ছে"))
            return
        }
        // Progress notification needs this on Android 13+; download runs either way.
        if (Build.VERSION.SDK_INT >= 33 && !isFinishing && !isDestroyed &&
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
                android.content.pm.PackageManager.PERMISSION_GRANTED) {
            try {
                requestPermissions(
                    arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7303)
            } catch (e: Exception) { /* download runs without it */ }
        }
        // Probe reply can land after the engine detached: a late
        // result.success then throws instead of completing Dart.
        fun reply(value: Any?) {
            try { result.success(value) } catch (e: Exception) { }
        }
        Downloads.probe(url, ref, "") { p ->
            val landing = p.ext.lowercase() in
                setOf("html", "htm", "php", "aspx", "jsp")
            when {
                !p.ok -> reply(mapOf("ok" to false,
                    "error" to p.error.ifBlank { "Link-টা download করা গেল না" }))
                landing -> reply(mapOf("ok" to false,
                    "error" to "এটা download page — browser-এ খুলে download করুন"))
                else -> {
                    // Two fast taps both passed the first duplicate
                    // check while probing: recheck before adding.
                    if (Downloads.list().any { it.url == url &&
                            it.state != DlState.DONE && it.state != DlState.FAILED }) {
                        reply(mapOf("ok" to true, "error" to "আগেই download হচ্ছে"))
                        return@probe
                    }
                    // Probe "bin" (octet-stream) trusts the caller's known
                    // video ext; HLS keeps the probe ext (ts/mp4).
                    val ext = if (p.hls) p.ext
                        else if (p.ext == "bin" && wantExt in
                            setOf("mp4", "mkv", "webm", "ts", "mov", "zip", "rar"))
                            wantExt
                        else p.ext.ifBlank { wantExt.ifBlank { "mp4" } }
                    val item = Downloads.add(DlRequest(
                        url = url,
                        name = name.ifBlank { p.name.ifBlank { "video" } },
                        ext = ext, ref = ref, hls = p.hls))
                    reply(mapOf("ok" to true, "id" to item.id))
                }
            }
        }
    }

    /**
     * Native page fetch (old build-91 AN.tubeText / AN.httpText).
     * Dart HttpClient alone broke most sources: no cookies (the
     * Verify browser's Cloudflare clearance lives in WebView
     * CookieManager and was never read), HTTP/1.1-only TLS
     * fingerprint, no age-gate/session cookie jar. This fetch uses
     * the WebView default UA (clearance cookies are UA-bound),
     * reads + stores CookieManager cookies per URL, sends the page
     * Referer, follows redirects manually (Referer kept https ->
     * https cross-host like a browser, dropped on downgrade;
     * Authorization/Cookie headers never cross hosts), gunzips,
     * caps the body at 6 MB. Args: url, referer, method, body,
     * headers (map), timeoutSec. Reply: {status, body, url,
     * contentType} or null on transport failure (Dart falls back).
     */
    private fun httpText(call: io.flutter.plugin.common.MethodCall,
                         result: MethodChannel.Result) {
        val startUrl = (call.argument<String>("url") ?: "").trim().take(8192)
        if (!startUrl.startsWith("http://", true) &&
            !startUrl.startsWith("https://", true)) {
            result.success(null); return
        }
        val referer0 = (call.argument<String>("referer") ?: "").take(4096)
        val method = (call.argument<String>("method") ?: "GET").uppercase()
            .let { if (it == "POST") "POST" else "GET" }
        val reqBody = (call.argument<String>("body") ?: "").take(262144)
        val timeoutMs = ((call.argument<Number>("timeoutSec")?.toInt() ?: 15)
            .coerceIn(3, 45)) * 1000
        @Suppress("UNCHECKED_CAST", "DEPRECATION")
        val extraHeaders = (call.argument<Map<String, String>>("headers")
            ?: emptyMap()).entries.take(16)
        fun reply(value: Any?) {
            try { result.success(value) } catch (e: Exception) { }
        }
        Thread {
            var out: Map<String, Any?>? = null
            try {
                val ua = try {
                    android.webkit.WebSettings.getDefaultUserAgent(this).replace("; wv", "")
                } catch (e: Exception) { "" }.ifBlank {
                    "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 " +
                        "(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
                }
                val cm = try { android.webkit.CookieManager.getInstance() }
                    catch (e: Exception) { null }
                var current = java.net.URL(startUrl)
                var referer = referer0
                var sendBody = if (method == "POST") reqBody else ""
                var headers = extraHeaders
                var hops = 0
                // Whole-fetch deadline: per-read timeouts alone let
                // a drip-feed body hang the resolver thread (and
                // the Dart future) far past timeoutSec.
                val deadlineMs = System.currentTimeMillis() +
                    timeoutMs + 10000L
                while (true) {
                    if (System.currentTimeMillis() > deadlineMs) break
                    val conn = current.openConnection()
                        as java.net.HttpURLConnection
                    conn.connectTimeout = timeoutMs
                    conn.readTimeout = timeoutMs
                    conn.instanceFollowRedirects = false
                    conn.requestMethod =
                        if (method == "POST" && hops == 0 ||
                            sendBody.isNotEmpty()) "POST" else "GET"
                    conn.setRequestProperty("User-Agent", ua)
                    conn.setRequestProperty("Accept",
                        "text/html,application/xhtml+xml,application/json,*/*")
                    conn.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                    conn.setRequestProperty("Accept-Encoding", "gzip")
                    conn.setRequestProperty("Upgrade-Insecure-Requests", "1")
                    if (referer.startsWith("http", true) &&
                        !(referer.startsWith("https://", true) &&
                            current.protocol == "http")) {
                        conn.setRequestProperty("Referer", referer)
                    }
                    for ((k, v) in headers) {
                        val name = k.trim()
                        if (name.isEmpty() || name.length > 64 ||
                            v.length > 4096 ||
                            name.any { it == ':' || it == '\r' || it == '\n' } ||
                            v.any { it == '\r' || it == '\n' }) continue
                        if (name.equals("host", true) ||
                            name.equals("content-length", true) ||
                            name.equals("connection", true)) continue
                        conn.setRequestProperty(name, v)
                    }
                    // WebView cookies for exactly this URL (Verify
                    // clearance, age gates, sessions). An explicit
                    // Cookie header from Dart wins over the jar.
                    if (headers.none { it.key.equals("cookie", true) }) {
                        try {
                            cm?.getCookie(current.toString())
                                ?.takeIf { it.isNotBlank() }
                                ?.let { conn.setRequestProperty("Cookie", it) }
                        } catch (e: Exception) { }
                    }
                    if (conn.requestMethod == "POST") {
                        conn.doOutput = true
                        if (headers.none {
                                it.key.equals("content-type", true) }) {
                            conn.setRequestProperty("Content-Type",
                                "application/x-www-form-urlencoded")
                        }
                        conn.outputStream.use {
                            it.write(sendBody.toByteArray(Charsets.UTF_8))
                        }
                    }
                    val status = conn.responseCode
                    // Store Set-Cookie back into the WebView jar so
                    // the next fetch / Verify browser share session.
                    try {
                        conn.headerFields.entries
                            .filter { it.key?.equals("Set-Cookie", true) == true }
                            .forEach { entry ->
                                entry.value.forEach { sc ->
                                    cm?.setCookie(current.toString(), sc)
                                }
                            }
                        cm?.flush()
                    } catch (e: Exception) { }
                    val location = conn.getHeaderField("Location")
                    if (status in 301..308 && status != 304 &&
                        !location.isNullOrBlank() && hops < 6) {
                        val next = java.net.URL(current, location)
                        if (next.protocol != "http" && next.protocol != "https") {
                            conn.disconnect(); break
                        }
                        try { conn.inputStream?.close() } catch (e: Exception) { }
                        conn.disconnect()
                        if (next.host != current.host ||
                            (current.protocol == "https" &&
                                next.protocol == "http")) {
                            headers = headers.filter {
                                !it.key.equals("authorization", true) &&
                                    !it.key.equals("cookie", true)
                            }
                        }
                        // Browser rule: referer for the redirect hop
                        // is the page that redirected (https only).
                        referer = if (current.protocol == "https" &&
                            next.protocol == "http") "" else current.toString()
                        if (status != 307 && status != 308) sendBody = ""
                        current = next
                        hops++
                        continue
                    }
                    val raw = try {
                        if (status >= 400) conn.errorStream else conn.inputStream
                    } catch (e: Exception) { null }
                    var body = ""
                    if (raw != null) {
                        val gz = (conn.contentEncoding ?: "")
                            .contains("gzip", true)
                        val stream = if (gz) java.util.zip.GZIPInputStream(raw)
                            else raw
                        val buf = java.io.ByteArrayOutputStream()
                        val chunk = ByteArray(64 * 1024)
                        stream.use { s ->
                            while (buf.size() < 6 * 1024 * 1024) {
                                if (System.currentTimeMillis() > deadlineMs) break
                                val n = s.read(chunk)
                                if (n < 0) break
                                buf.write(chunk, 0,
                                    minOf(n, 6 * 1024 * 1024 - buf.size()))
                            }
                        }
                        body = String(buf.toByteArray(), Charsets.UTF_8)
                    }
                    out = mapOf(
                        "status" to status,
                        "body" to body,
                        "url" to current.toString(),
                        "contentType" to (conn.contentType ?: ""))
                    conn.disconnect()
                    break
                }
            } catch (e: Exception) {
                out = null
            }
            runOnUiThread { reply(out) }
        }.start()
    }

    /**
     * Native image bytes, Mitaku only. mitaku.net 403s the Dart
     * image client and the Worker /img proxy, so Jerk Frames
     * Mitaku covers/photos sat on letter placeholders even though
     * the kiutaku listing loaded. Same WebView UA + CookieManager
     * jar as httpText (Verify clearance reaches it), binary-safe,
     * host-allowlisted to mitaku.net, 8 MB cap. Reply: ByteArray
     * or null on any failure (Dart falls back to the image chain).
     */
    /** Save photo bytes to Pictures/Onair (Mitaku download). */
    private fun savePhotoBytes(call: io.flutter.plugin.common.MethodCall,
                               result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        val ext = (call.argument<String>("ext") ?: "jpg")
            .lowercase().filter { it.isLetterOrDigit() }.take(5)
            .ifBlank { "jpg" }
        val name = (call.argument<String>("name") ?: "photo")
            .replace(Regex("[^A-Za-z0-9 _-]"), "").trim().take(80)
            .ifBlank { "photo" }
        if (bytes == null || bytes.isEmpty() ||
            bytes.size > 25 * 1024 * 1024) {
            result.success(false); return
        }
        Thread {
            var ok = false
            try {
                val mime = when (ext) {
                    "png" -> "image/png"
                    "webp" -> "image/webp"
                    else -> "image/jpeg"
                }
                val values = android.content.ContentValues().apply {
                    put(android.provider.MediaStore.Images.Media.DISPLAY_NAME,
                        "$name.$ext")
                    put(android.provider.MediaStore.Images.Media.MIME_TYPE, mime)
                    if (android.os.Build.VERSION.SDK_INT >= 29) {
                        put(android.provider.MediaStore.Images.Media
                            .RELATIVE_PATH, "Pictures/Onair")
                        put(android.provider.MediaStore.Images.Media
                            .IS_PENDING, 1)
                    }
                }
                val uri = contentResolver.insert(
                    android.provider.MediaStore.Images.Media
                        .EXTERNAL_CONTENT_URI, values)
                if (uri != null) {
                    contentResolver.openOutputStream(uri)?.use {
                        it.write(bytes)
                    }
                    if (android.os.Build.VERSION.SDK_INT >= 29) {
                        values.clear()
                        values.put(android.provider.MediaStore.Images
                            .Media.IS_PENDING, 0)
                        contentResolver.update(uri, values, null, null)
                    }
                    ok = true
                }
            } catch (e: Exception) { ok = false }
            runOnUiThread {
                try { result.success(ok) } catch (e: Exception) { }
            }
        }.start()
    }

    private fun httpBytes(call: io.flutter.plugin.common.MethodCall,
                          result: MethodChannel.Result) {
        val startUrl = (call.argument<String>("url") ?: "").trim().take(8192)
        val referer0 = (call.argument<String>("referer") ?: "").take(4096)
        val timeoutMs = ((call.argument<Number>("timeoutSec")?.toInt() ?: 15)
            .coerceIn(3, 30)) * 1000
        fun reply(value: Any?) {
            try { result.success(value) } catch (e: Exception) { }
        }
        val startHost = try {
            java.net.URL(startUrl).host.lowercase()
        } catch (e: Exception) { "" }
        if (!startUrl.startsWith("https://", true) ||
            (startHost != "mitaku.net" &&
                !startHost.endsWith(".mitaku.net"))) {
            result.success(null); return
        }
        Thread {
            var out: ByteArray? = null
            try {
                val ua = try {
                    android.webkit.WebSettings.getDefaultUserAgent(this).replace("; wv", "")
                } catch (e: Exception) { "" }.ifBlank {
                    "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 " +
                        "(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
                }
                val cm = try { android.webkit.CookieManager.getInstance() }
                    catch (e: Exception) { null }
                var current = java.net.URL(startUrl)
                var referer = referer0
                var hops = 0
                val deadlineMs = System.currentTimeMillis() + timeoutMs + 5000L
                while (true) {
                    if (System.currentTimeMillis() > deadlineMs) break
                    val host = current.host.lowercase()
                    if (host != "mitaku.net" &&
                        !host.endsWith(".mitaku.net")) break
                    val conn = current.openConnection()
                        as java.net.HttpURLConnection
                    conn.connectTimeout = timeoutMs
                    conn.readTimeout = timeoutMs
                    conn.instanceFollowRedirects = false
                    conn.requestMethod = "GET"
                    conn.setRequestProperty("User-Agent", ua)
                    conn.setRequestProperty("Accept",
                        "image/webp,image/png,image/jpeg,image/*,*/*;q=0.8")
                    conn.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                    conn.setRequestProperty("Sec-Fetch-Dest", "image")
                    conn.setRequestProperty("Sec-Fetch-Mode", "no-cors")
                    conn.setRequestProperty("Sec-Fetch-Site", "same-site")
                    if (referer.startsWith("https://", true)) {
                        conn.setRequestProperty("Referer", referer)
                    }
                    try {
                        // Cookies only over https (bug 7).
                        if (current.protocol == "https")
                            cm?.getCookie(current.toString())
                            ?.takeIf { it.isNotBlank() }
                            ?.let { conn.setRequestProperty("Cookie", it) }
                    } catch (e: Exception) { }
                    val status = conn.responseCode
                    try {
                        conn.headerFields.entries
                            .filter { it.key?.equals("Set-Cookie", true) == true }
                            .forEach { entry ->
                                entry.value.forEach { sc ->
                                    cm?.setCookie(current.toString(), sc)
                                }
                            }
                        cm?.flush()
                    } catch (e: Exception) { }
                    val location = conn.getHeaderField("Location")
                    if (status in 301..308 && status != 304 &&
                        !location.isNullOrBlank() && hops < 4) {
                        val next = java.net.URL(current, location)
                        try { conn.inputStream?.close() } catch (e: Exception) { }
                        conn.disconnect()
                        if (next.protocol != "https") break
                        referer = current.toString()
                        current = next
                        hops++
                        continue
                    }
                    if (status in 200..299) {
                        val raw = conn.inputStream
                        if (raw != null) {
                            val buf = java.io.ByteArrayOutputStream()
                            val chunk = ByteArray(64 * 1024)
                            raw.use { s ->
                                while (buf.size() < 8 * 1024 * 1024) {
                                    if (System.currentTimeMillis() >
                                        deadlineMs) break
                                    val n = s.read(chunk)
                                    if (n < 0) break
                                    buf.write(chunk, 0, minOf(n,
                                        8 * 1024 * 1024 - buf.size()))
                                }
                            }
                            val bytes = buf.toByteArray()
                            // Real image magic only: a Cloudflare
                            // HTML page must not seat as a photo.
                            if (bytes.size > 100 &&
                                ((bytes[0] == 0xFF.toByte() &&
                                    bytes[1] == 0xD8.toByte()) ||
                                 (bytes[0] == 0x89.toByte() &&
                                    bytes[1] == 0x50.toByte()) ||
                                 (bytes[0] == 0x47.toByte() &&
                                    bytes[1] == 0x49.toByte()) ||
                                 (bytes.size > 12 &&
                                    bytes[0] == 0x52.toByte() &&
                                    bytes[8] == 0x57.toByte()))) {
                                out = bytes
                            }
                        }
                    }
                    conn.disconnect()
                    break
                }
            } catch (e: Exception) {
                out = null
            }
            runOnUiThread { reply(out) }
        }.start()
    }

    // ---- Mitaku image via hidden WebView session ------------------
    // mitaku.net Cloudflare walls plain HttpURLConnection even
    // with the Verify jar + browser UA (phone FAIL 2026-12-26:
    // cards stayed letter placeholders), and every proxy leg
    // (Worker /img 502, weserv, wp.com photon) 403s live. The
    // old HTML app loaded these <img>s inside a real WebView,
    // so do the same: one offscreen mitaku.net session (real
    // browser engine, clearance cookies shared with Verify),
    // same-origin fetch per image, bytes back to Dart. Serial
    // queue: a 20-card grid reuses the one warm session instead
    // of spawning 20 WebViews. mitaku.net hosts only.
    private class MkJob(val url: String, val limitMs: Long,
                        val cb: (ByteArray?) -> Unit) {
        // Clock starts when queued, same as the Dart-side timeout,
        // so a job that waited too long is dropped, not run late.
        val born: Long = System.currentTimeMillis()
    }
    private val mkQueue = java.util.ArrayDeque<MkJob>()
    private var mkActive = false
    private var mkView: android.webkit.WebView? = null
    private var mkReady = false
    private val mkUi = android.os.Handler(android.os.Looper.getMainLooper())
    private var mkIdle: Runnable? = null

    private fun mitakuImage(call: io.flutter.plugin.common.MethodCall,
                            result: MethodChannel.Result) {
        val url = (call.argument<String>("url") ?: "").trim().take(8192)
        val host = try { java.net.URL(url).host.lowercase() }
            catch (e: Exception) { "" }
        if (!url.startsWith("https://", true) ||
            (host != "mitaku.net" && !host.endsWith(".mitaku.net"))) {
            result.success(null); return
        }
        val limitMs = ((call.argument<Number>("timeoutSec")?.toInt() ?: 25)
            .coerceIn(10, 40)) * 1000L
        var replied = false
        val cb: (ByteArray?) -> Unit = { b ->
            if (!replied) {
                replied = true
                try { result.success(b) } catch (e: Exception) { }
            }
        }
        runOnUiThread {
            if (mkQueue.size >= 60) cb(null) else {
                mkQueue.add(MkJob(url, limitMs, cb))
                mkPump()
            }
        }
    }

    private fun mkPump() {
        if (mkActive) return
        val job = mkQueue.poll() ?: return
        if (System.currentTimeMillis() - job.born > job.limitMs) {
            try { job.cb(null) } catch (e: Exception) { }
            mkPump()
            return
        }
        mkActive = true
        mkIdle?.let { mkUi.removeCallbacks(it) }
        val born = job.born
        fun fin(b: ByteArray?) {
            mkActive = false
            try { job.cb(b) } catch (e: Exception) { }
            // Keep the warm session briefly for the rest of the
            // grid, then destroy it (no permanent WebView).
            mkIdle = Runnable {
                if (!mkActive && mkQueue.isEmpty()) {
                    try { (mkView?.parent as? android.view.ViewGroup)
                        ?.removeView(mkView) } catch (e: Exception) { }
                    try { mkView?.stopLoading(); mkView?.destroy() }
                    catch (e: Exception) { }
                    mkView = null; mkReady = false
                }
            }
            mkUi.postDelayed(mkIdle!!, 90000L)
            mkPump()
        }
        mkEnsureSession(born, job.limitMs) { ok ->
            if (!ok) { mkDirect(job, born) { fin(it) }; return@mkEnsureSession }
            mkFetch(job, born) { b ->
                if (b != null) fin(b)
                else mkDirect(job, born) { fin(it) }
            }
        }
    }

    @android.annotation.SuppressLint("SetJavaScriptEnabled")
    private fun mkEnsureSession(born: Long, limitMs: Long,
                                done: (Boolean) -> Unit) {
        if (mkReady && mkView != null) { done(true); return }
        try {
            var v = mkView
            if (v == null) {
                v = android.webkit.WebView(this)
                mkView = v
                try {
                    v.translationX = -6000f
                    v.isClickable = false
                    v.isFocusable = false
                    (window.decorView as android.view.ViewGroup)
                        .addView(v, FrameLayout.LayoutParams(1080, 1920))
                } catch (e: Exception) {
                    try { v.layout(0, 0, 1080, 1920) }
                    catch (e2: Exception) { }
                }
                val ua = try {
                    android.webkit.WebSettings.getDefaultUserAgent(this)
                        .replace("; wv", "")
                } catch (e: Exception) { "" }.ifBlank {
                    "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 " +
                        "(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
                }
                v.settings.javaScriptEnabled = true
                v.settings.domStorageEnabled = true
                v.settings.userAgentString = ua
                v.settings.blockNetworkImage = false
                v.settings.mediaPlaybackRequiresUserGesture = true
                v.settings.javaScriptCanOpenWindowsAutomatically = false
                v.settings.setSupportMultipleWindows(false)
                v.settings.allowFileAccess = false
                v.settings.allowContentAccess = false
                try {
                    android.webkit.CookieManager.getInstance()
                        .setAcceptThirdPartyCookies(v, true)
                } catch (e: Exception) { }
                v.webViewClient = object : android.webkit.WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        view: android.webkit.WebView,
                        request: android.webkit.WebResourceRequest
                    ): Boolean {
                        val sc = request.url.scheme ?: ""
                        return !(sc == "http" || sc == "https")
                    }
                }
            }
            val probe = "(function(){try{return JSON.stringify({" +
                "r:document.readyState,t:document.title||''," +
                "h:location.hostname})}catch(e){return ''}})()"
            fun poll() {
                val view = mkView
                if (view == null) { done(false); return }
                if (System.currentTimeMillis() - born > limitMs) {
                    done(false); return
                }
                try {
                    view.evaluateJavascript(probe) { raw ->
                        var ok = false
                        try {
                            val str = org.json.JSONTokener(raw ?: "null")
                                .nextValue() as? String
                            val o = if (str.isNullOrEmpty()) null
                                else org.json.JSONObject(str)
                            if (o != null) {
                                val title = o.optString("t").trim()
                                val h = o.optString("h").lowercase()
                                ok = o.optString("r") == "complete" &&
                                    (h == "mitaku.net" ||
                                        h.endsWith(".mitaku.net")) &&
                                    !Regex("(?i)^(just a moment|" +
                                        "attention required|checking|" +
                                        "verify you are human|" +
                                        "security check|are you human)")
                                        .containsMatchIn(title)
                            }
                        } catch (e: Exception) { }
                        if (ok) {
                            mkReady = true
                            try { android.webkit.CookieManager
                                .getInstance().flush() }
                            catch (e: Exception) { }
                            done(true)
                        } else {
                            mkUi.postDelayed({ poll() }, 700L)
                        }
                    }
                } catch (e: Exception) { done(false) }
            }
            v.loadUrl("https://mitaku.net/")
            mkUi.postDelayed({ poll() }, 1200L)
        } catch (e: Exception) { done(false) }
    }

    private fun mkFetch(job: MkJob, born: Long,
                        done: (ByteArray?) -> Unit) {
        val v = mkView ?: run { done(null); return }
        val quoted = org.json.JSONObject.quote(job.url)
        val js = "(function(){window.__mk={s:'run'};" +
            "fetch($quoted,{credentials:'include'})" +
            ".then(function(r){if(!r.ok)throw r.status;return r.blob()})" +
            ".then(function(b){var fr=new FileReader();" +
            "fr.onload=function(){window.__mk={s:'ok',d:fr.result}};" +
            "fr.onerror=function(){window.__mk={s:'err'}};" +
            "fr.readAsDataURL(b)})" +
            ".catch(function(e){window.__mk={s:'err',e:''+e}});" +
            "return 'go'})()"
        try { v.evaluateJavascript(js) { } }
        catch (e: Exception) { done(null); return }
        mkPollData(job, born, done)
    }

    // Direct-image leg: navigate the session WebView to the
    // image itself (browser navigation, the old <img> path),
    // then canvas-extract. Session is spent afterwards.
    private fun mkDirect(job: MkJob, born: Long,
                         done: (ByteArray?) -> Unit) {
        val v = mkView ?: run { done(null); return }
        mkReady = false
        try { v.loadUrl(job.url) } catch (e: Exception) {
            done(null); return
        }
        val js = "(function(){try{var im=document.images&&" +
            "document.images[0];if(!im||!im.naturalWidth)return 'wait';" +
            "var c=document.createElement('canvas');" +
            "c.width=im.naturalWidth;c.height=im.naturalHeight;" +
            "c.getContext('2d').drawImage(im,0,0);" +
            "window.__mk={s:'ok',d:c.toDataURL('image/jpeg',0.92)};" +
            "return 'ok'}catch(e){return 'err'}})()"
        fun poll() {
            if (System.currentTimeMillis() - born > job.limitMs) {
                done(null); return
            }
            try {
                v.evaluateJavascript(js) { raw ->
                    val str = try {
                        org.json.JSONTokener(raw ?: "null")
                            .nextValue() as? String
                    } catch (e: Exception) { null }
                    when (str) {
                        "ok" -> mkReadData(job, born, done)
                        "err" -> done(null)
                        else -> mkUi.postDelayed({ poll() }, 700L)
                    }
                }
            } catch (e: Exception) { done(null) }
        }
        mkUi.postDelayed({ poll() }, 1200L)
    }

    private fun mkPollData(job: MkJob, born: Long,
                           done: (ByteArray?) -> Unit) {
        val v = mkView ?: run { done(null); return }
        if (System.currentTimeMillis() - born > job.limitMs) {
            done(null); return
        }
        val probe = "(function(){try{var m=window.__mk||{};" +
            "return JSON.stringify({s:m.s||''," +
            "n:m.d?m.d.length:0})}catch(e){return ''}})()"
        try {
            v.evaluateJavascript(probe) { raw ->
                var state = ""
                try {
                    val str = org.json.JSONTokener(raw ?: "null")
                        .nextValue() as? String
                    val o = if (str.isNullOrEmpty()) null
                        else org.json.JSONObject(str)
                    state = o?.optString("s") ?: ""
                } catch (e: Exception) { }
                when (state) {
                    "ok" -> mkReadData(job, born, done)
                    "err" -> done(null)
                    else -> mkUi.postDelayed(
                        { mkPollData(job, born, done) }, 500L)
                }
            }
        } catch (e: Exception) { done(null) }
    }

    // Read window.__mk.d (data URL) in chunks: a full photo
    // data URL can be several MB through evaluateJavascript.
    private fun mkReadData(job: MkJob, born: Long,
                           done: (ByteArray?) -> Unit) {
        val v = mkView ?: run { done(null); return }
        val sb = StringBuilder()
        fun chunk(from: Int) {
            if (System.currentTimeMillis() - born > job.limitMs + 10000L) {
                done(null); return
            }
            val js = "(function(){try{var d=(window.__mk||{}).d||'';" +
                "return d.substring($from,${from + 400000})}" +
                "catch(e){return ''}})()"
            try {
                v.evaluateJavascript(js) { raw ->
                    val str = try {
                        org.json.JSONTokener(raw ?: "null")
                            .nextValue() as? String
                    } catch (e: Exception) { null }
                    if (str.isNullOrEmpty()) {
                        done(mkDecode(sb.toString()))
                    } else {
                        sb.append(str)
                        if (sb.length > 12 * 1024 * 1024) done(null)
                        else chunk(from + str.length)
                    }
                }
            } catch (e: Exception) { done(null) }
        }
        chunk(0)
    }

    private fun mkDecode(dataUrl: String): ByteArray? {
        return try {
            val comma = dataUrl.indexOf(',')
            if (comma < 0) return null
            val bytes = android.util.Base64.decode(
                dataUrl.substring(comma + 1),
                android.util.Base64.DEFAULT)
            if (bytes.size > 100 && bytes.size <= 8 * 1024 * 1024 &&
                ((bytes[0] == 0xFF.toByte() &&
                    bytes[1] == 0xD8.toByte()) ||
                 (bytes[0] == 0x89.toByte() &&
                    bytes[1] == 0x50.toByte()) ||
                 (bytes[0] == 0x47.toByte() &&
                    bytes[1] == 0x49.toByte()) ||
                 (bytes.size > 12 &&
                    bytes[0] == 0x52.toByte() &&
                    bytes[8] == 0x57.toByte()))) bytes else null
        } catch (e: Exception) { null }
    }

    // ---- Hidden browser page (old build-91 hiddenPageText) ----------
    // Hanime / HentaiHaven answer a plain HTTP request with a
    // Cloudflare check or an empty JS shell. The old app then opened
    // the page in a hidden WebView and read the rendered HTML; the
    // Flutter port lost that fallback, so the Hentai list stayed
    // blank. Max 3 pages at once, queue of 20, never shown.
    private class HpJob(
        val url: String,
        val waitFor: String,
        val limitMs: Long,
        val initJs: String,
        val html: String,
        val baseUrl: String,
        // Enqueue stamp + queue allowance: a job Dart has
        // already given up on (its deadline is roughly
        // limit + queueSec) must never start and burn a
        // hidden slot for its full limit (recheck M5).
        val enqueuedAt: Long,
        val queueMs: Long,
        val cb: (String?) -> Unit
    )

    private val hpQueue = java.util.ArrayDeque<HpJob>()
    private var hpActive = 0
    private var hpSweep = false
    private val hpUi = android.os.Handler(android.os.Looper.getMainLooper())

    private fun hiddenPage(call: io.flutter.plugin.common.MethodCall,
                           result: MethodChannel.Result) {
        val url = (call.argument<String>("url") ?: "").trim().take(8192)
        if (!url.startsWith("http://", true) &&
            !url.startsWith("https://", true)) {
            result.success(null); return
        }
        val waitFor = (call.argument<String>("waitFor") ?: "").take(200)
        // Ai Slop generation queues inside the Perchance embed and
        // can legitimately take over 40s; other callers pass <= 40
        // and are unchanged by the higher cap.
        val limitMs = ((call.argument<Number>("timeoutSec")?.toInt() ?: 18)
            .coerceIn(5, 90)) * 1000L
        val initJs = (call.argument<String>("initJs") ?: "").take(4000)
        val queueSec = (call.argument<Number>("queueSec")?.toInt() ?: 0)
            .coerceIn(0, 600)
        // Ai Slop parent page: loaded from the embed's own origin
        // so the embed iframe has a real parent (handshake) and
        // shared localStorage. Only Perchance origins may be
        // spoofed as a base — anything else is refused.
        val html = (call.argument<String>("html") ?: "").take(30000)
        val baseUrl = (call.argument<String>("baseUrl") ?: "").take(200)
        if (html.isNotEmpty()) {
            val host = try {
                android.net.Uri.parse(baseUrl).host?.lowercase() ?: ""
            } catch (e: Exception) { "" }
            if (!baseUrl.startsWith("https://", true) ||
                (host != "image-generation.perchance.org" &&
                    host != "perchance.org")) {
                result.success(null); return
            }
        }
        var replied = false
        val cb: (String?) -> Unit = { t ->
            if (!replied) {
                replied = true
                try { result.success(t) } catch (e: Exception) { }
            }
        }
        runOnUiThread {
            if (hpQueue.size >= 20) {
                cb(null)
            } else {
                hpQueue.add(HpJob(url, waitFor, limitMs, initJs, html,
                    baseUrl, System.currentTimeMillis(),
                    limitMs + queueSec * 1000L + 5000L, cb))
                hpPump()
            }
        }
    }

    private fun hpPump() {
        // Max 3 hidden pages as before, except Ai Slop
        // generation (slopOut jobs) may take a 4th slot:
        // 6 tiles then run 4+2 instead of 3+3 waves
        // (Ruposh 2026-12-27: Ai Slop still slow). Other
        // callers (Verify/JavGG/HDPlay4u...) never exceed
        // the old 3, and a queued non-slop job is not
        // blocked behind a slop job that cannot start.
        // Drop expired queued jobs first: Dart already timed
        // out on them (superseded Ai Slop tiles, trailer /
        // shorts jobs past their cap), so running them only
        // blocks Verify/JavGG/the next batch.
        val nowMs = System.currentTimeMillis()
        val expired = hpQueue.filter {
            nowMs - it.enqueuedAt > it.queueMs
        }
        for (job in expired) {
            hpQueue.remove(job)
            try { job.cb(null) } catch (e: Exception) { }
        }
        while (true) {
            // Priority: ad-code prefetch (slopPrio) first,
            // then normal jobs, Ai Slop warm-up (slopWarm)
            // last — warm never takes a slot ahead of
            // queued generation. FIFO inside each class.
            val eligible = hpQueue.filter {
                hpActive < 3 ||
                    (hpActive < 4 && it.initJs.contains("slopOut"))
            }
            val job = eligible.firstOrNull {
                it.initJs.contains("slopPrio")
            } ?: eligible.firstOrNull {
                !it.initJs.contains("slopWarm")
            } ?: eligible.firstOrNull() ?: break
            hpQueue.remove(job)
            hpActive++
            hpRun(job) { t ->
                hpActive--
                try { job.cb(t) } catch (e: Exception) { }
                hpPump()
            }
        }
        // Periodic queue-expiry sweep: expired jobs used
        // to sit until the next enqueue/finish, so with
        // every slot busy nothing ever dropped them.
        if (hpQueue.isNotEmpty() && !hpSweep) {
            hpSweep = true
            hpUi.postDelayed({
                hpSweep = false
                hpPump()
            }, 5000L)
        }
    }

    @android.annotation.SuppressLint("SetJavaScriptEnabled")
    private fun hpRun(job: HpJob, fin: (String?) -> Unit) {
        var w: android.webkit.WebView? = null
        var done = false
        val born = System.currentTimeMillis()
        var lastLen = -1
        var stable = 0
        var pollCount = 0
        var lastHtml: String? = null
        val childWindows = mutableListOf<android.webkit.WebView>()
        fun end(t: String?) {
            if (done) return
            done = true
            // Persist any clearance cookie this hidden page
            // earned (JavFilms/JAV Cloudflare) before the
            // WebView dies: without flush the next native
            // fetch / Verify browser could lose it on
            // process death and re-wall the site.
            try {
                android.webkit.CookieManager.getInstance().flush()
            } catch (e: Exception) { }
            for (c in childWindows) {
                try { (c.parent as? android.view.ViewGroup)?.removeView(c) } catch (e: Exception) { }
                try { c.stopLoading(); c.destroy() } catch (e: Exception) { }
            }
            childWindows.clear()
            try { (w?.parent as? android.view.ViewGroup)?.removeView(w) } catch (e: Exception) { }
            try { w?.stopLoading(); w?.destroy() } catch (e: Exception) { }
            w = null
            fin(t)
        }
        // Watchdog independent of the poll chain: poll()
        // reschedules only inside the evaluateJavascript
        // callback, so a hung renderer used to leak this
        // slot for the whole app session (capacity 4->0,
        // generation never works until restart). The slot
        // is now always released by limit + 5s; end() is
        // done-guarded, success path unchanged.
        hpUi.postDelayed({ end(lastHtml) }, job.limitMs + 5000L)
        try {
            val v = android.webkit.WebView(this)
            w = v
            // A page that is not on a window counts as hidden for
            // Cloudflare and its check never finishes: it is put on the
            // window, far outside the visible area.
            try {
                v.translationX = -6000f
                v.isClickable = false
                v.isFocusable = false
                (window.decorView as android.view.ViewGroup)
                    .addView(v, FrameLayout.LayoutParams(1080, 1920))
            } catch (e: Exception) {
                try { v.layout(0, 0, 1080, 1920) } catch (e2: Exception) { }
            }
            val ua = try {
                android.webkit.WebSettings.getDefaultUserAgent(this).replace("; wv", "")
            } catch (e: Exception) { "" }.ifBlank {
                "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 " +
                    "(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
            }
            v.settings.javaScriptEnabled = true
            v.settings.domStorageEnabled = true
            v.settings.userAgentString = ua
            // Ai Slop generation: the generated image itself
            // must load in the embed so it can be read back.
            // Warm-up / ad-code jobs (waitFor slopReady)
            // need no images — blocking them saves the
            // bandwidth/CPU they used to steal from tiles.
            // Every other hidden page blocked as before.
            v.settings.blockNetworkImage =
                !job.initJs.contains("slopOut") ||
                    job.waitFor == "slopReady"
            v.settings.mediaPlaybackRequiresUserGesture = true
            if (job.initJs.isNotEmpty()) {
                // Ai Slop: the Perchance embed runs Turnstile and
                // may open a verify/ad window; without a chrome
                // client and multiple-window support that handshake
                // can stall forever in a bare WebView. Dialogs are
                // answered silently — this page is never shown.
                v.settings.javaScriptCanOpenWindowsAutomatically = true
                v.settings.setSupportMultipleWindows(true)
                v.settings.mixedContentMode =
                    android.webkit.WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                try {
                    android.webkit.CookieManager.getInstance()
                        .setAcceptCookie(true)
                } catch (e: Exception) { }
                v.webChromeClient = object : android.webkit.WebChromeClient() {
                    override fun onJsAlert(
                        view: android.webkit.WebView?, url: String?,
                        message: String?,
                        result: android.webkit.JsResult?
                    ): Boolean { result?.confirm(); return true }
                    override fun onJsConfirm(
                        view: android.webkit.WebView?, url: String?,
                        message: String?,
                        result: android.webkit.JsResult?
                    ): Boolean { result?.confirm(); return true }
                    override fun onJsPrompt(
                        view: android.webkit.WebView?, url: String?,
                        message: String?, defaultValue: String?,
                        result: android.webkit.JsPromptResult?
                    ): Boolean { result?.confirm(defaultValue ?: ""); return true }
                    override fun onCreateWindow(
                        view: android.webkit.WebView?, isDialog: Boolean,
                        isUserGesture: Boolean,
                        resultMsg: android.os.Message?
                    ): Boolean {
                        return try {
                            val child = android.webkit.WebView(this@MainActivity)
                            child.settings.javaScriptEnabled = true
                            child.settings.domStorageEnabled = true
                            child.settings.userAgentString = ua
                            child.webViewClient = android.webkit.WebViewClient()
                            child.translationX = -6000f
                            (window.decorView as android.view.ViewGroup)
                                .addView(child, FrameLayout.LayoutParams(1080, 1920))
                            childWindows.add(child)
                            val transport = resultMsg?.obj as?
                                android.webkit.WebView.WebViewTransport
                            transport?.webView = child
                            resultMsg?.sendToTarget()
                            true
                        } catch (e: Exception) { false }
                    }
                    override fun onCloseWindow(view: android.webkit.WebView?) {
                        if (view != null) {
                            childWindows.remove(view)
                            try {
                                (view.parent as? android.view.ViewGroup)
                                    ?.removeView(view)
                            } catch (e: Exception) { }
                            try { view.destroy() } catch (e: Exception) { }
                        }
                    }
                }
            } else {
                v.settings.javaScriptCanOpenWindowsAutomatically = false
                v.settings.setSupportMultipleWindows(false)
            }
            v.settings.allowFileAccess = false
            v.settings.allowContentAccess = false
            try {
                android.webkit.CookieManager.getInstance()
                    .setAcceptThirdPartyCookies(v, true)
            } catch (e: Exception) { }
            fun injectInitJs() {
                if (job.initJs.isEmpty() || done) return
                try { v.evaluateJavascript(job.initJs) { } }
                catch (e: Exception) { }
            }
            v.webViewClient = object : android.webkit.WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: android.webkit.WebView,
                    request: android.webkit.WebResourceRequest
                ): Boolean {
                    val sc = request.url.scheme ?: ""
                    return !(sc == "http" || sc == "https")
                }
                override fun onPageStarted(
                    view: android.webkit.WebView, url: String?,
                    favicon: android.graphics.Bitmap?
                ) {
                    // Earliest chance to set page-origin state (Ai
                    // Slop: Perchance safety setting) before the
                    // page's own scripts finish; poll re-injects.
                    injectInitJs()
                }
            }
            val chalTitle = Regex("(?i)(^(just a moment|attention required)|" +
                "checking (your )?browser|verify you are human|security check|" +
                "are you human)")
            val chalBody = Regex("(?i)cf-challenge-running|id=\"challenge-form\"")
            // Ai Slop probe (initJs carrying slopOut) returns only #slopOut;
            // other initJs jobs (BestJavPorn videplay click-drive)
            // keep the full-HTML probe below so their marker +
            // built iframe are readable. Ai Slop probe returns only #slopOut (+ ready marker
            // + a body-text snippet): hauling the whole outerHTML
            // through evaluateJavascript every 700ms starves the
            // embed/Turnstile JS on the UI thread, and the result
            // image is already seated in #slopOut by the capture
            // hook / finished message. Other callers keep the
            // full-HTML probe exactly as before.
            val probe = if (job.initJs.contains("slopOut"))
                "(function(){try{var t=document.title||'';" +
                "var r=document.readyState;" +
                "var out=document.getElementById('slopOut');" +
                "var h=out?out.textContent:'';" +
                "if(document.getElementById('slopReady'))h+=' slopReady';" +
                // Diag explicitly: it sits at the end of body,
                // past the 1200-char snippet on a big page, and
                // a display:none diag never shows in innerText
                // at all (phone diag 2026-12-26: A2 showed only
                // 'slopReady', hiding why it failed).
                "var dg=document.getElementById('slopDiag');" +
                "if(dg)h+=' '+dg.textContent;" +
                "h+=' '+((document.body?document.body.innerText:'')||'').slice(0,1200);" +
                "return JSON.stringify({r:r,t:t,n:h.length,h:h})}" +
                "catch(e){return ''}})()"
            else "(function(){try{var t=document.title||'';" +
                "var r=document.readyState;" +
                // waitFor jobs (trailer/shorts stamps): the
                // stamp is the real gate, so return the DOM
                // even while readyState sits at 'interactive'
                // (long-polling feed pages never reach
                // 'complete' and the stamped videos were
                // thrown away). Challenge titles still gate.
                // waitFor-empty callers keep the complete gate.
                (if (job.waitFor.isEmpty())
                    "if(r!=='complete'||/(^(just a moment|attention required)|"
                else
                    "if(/(^(just a moment|attention required)|") +
                "checking (your )?browser|verify you are human|security check|" +
                "are you human)/i.test(t.trim())){" +
                "return JSON.stringify({r:r,t:t,n:0,h:''})}" +
                "var h=document.documentElement?" +
                "document.documentElement.outerHTML:'';" +
                "return JSON.stringify({r:r,t:t,n:h.length,h:h})}" +
                "catch(e){return ''}})()"
            // Lite probe for most Ai Slop polls: #slopOut +
            // ready marker + title only. The full probe's
            // body innerText slice forces layout of a
            // 1080x1920 page every 350ms x4 WebViews,
            // competing with the embed/Turnstile JS that
            // must finish. Full probe every 4th poll and
            // after 25s (diag/challenge body), seat
            // detection unchanged on lite polls.
            val probeLite = "(function(){try{" +
                "var out=document.getElementById('slopOut');" +
                "var h=out?out.textContent:'';" +
                "if(document.getElementById('slopReady'))h+=' slopReady';" +
                "return JSON.stringify({r:document.readyState," +
                "t:document.title||'',n:h.length,h:h})}" +
                "catch(e){return ''}})()"
            fun poll() {
                if (done) return
                if (System.currentTimeMillis() - born > job.limitMs) {
                    end(lastHtml); return
                }
                // Re-inject: onPageStarted can land before the
                // origin document exists, and the hook must be
                // installed whenever the image arrives. Ai Slop
                // hooks guard themselves (window.__sa/__slopCap),
                // so re-parsing ~3.7KB of JS every 350ms in 4
                // WebViews only starved the embed/Turnstile JS
                // on the UI thread: slop jobs inject on the
                // first polls, then sparsely (navigation wipe
                // is covered by onPageStarted + the sparse
                // pass). Other initJs jobs keep every-poll
                // injection exactly as before.
                pollCount++
                if (!job.initJs.contains("slopOut") ||
                    pollCount <= 6 || pollCount % 10 == 0) {
                    injectInitJs()
                }
                try {
                    val useProbe = if (job.initJs.contains("slopOut") &&
                        pollCount % 4 != 0 &&
                        System.currentTimeMillis() - born <= 25000L)
                        probeLite else probe
                    v.evaluateJavascript(useProbe) { raw ->
                        try {
                            val str = org.json.JSONTokener(raw ?: "null")
                                .nextValue() as? String
                            val o = if (str.isNullOrEmpty()) null
                                else org.json.JSONObject(str)
                            if (o != null) {
                                val title = o.optString("t")
                                val html = o.optString("h")
                                val chal = chalTitle.containsMatchIn(title.trim()) ||
                                    chalBody.containsMatchIn(html.take(20000))
                                if (job.initJs.isNotEmpty() && chal &&
                                    System.currentTimeMillis() - born > 40000) {
                                    // Ai Slop only: a Cloudflare
                                    // challenge still standing after
                                    // 40s will not mint a Turnstile
                                    // token in this WebView; fail
                                    // fast into the fallback lane
                                    // instead of burning the full cap.
                                    end(lastHtml)
                                    return@evaluateJavascript
                                }
                                val n = o.optInt("n")
                                if (job.initJs.isNotEmpty() && !chal &&
                                    ((job.waitFor.isNotEmpty() &&
                                        html.contains(job.waitFor)) ||
                                        // Ai Slop verdicts only:
                                        // a trailer/shorts page
                                        // with one inline data-png
                                        // icon must not end the
                                        // job before its stamp.
                                        (job.initJs.contains("slopOut") &&
                                            (html.contains("slopError:") ||
                                                html.contains("data:image/png;base64,iVBOR") ||
                                                html.contains("data:image/webp;base64,UklGR"))))) {
                                    // Finished image (or a definite
                                    // blocked verdict) is seated;
                                    // waiting for HTML length to
                                    // stabilise only risks the cap.
                                    end(html)
                                    return@evaluateJavascript
                                }
                                if (!chal &&
                                    (o.optString("r") == "complete" ||
                                        job.waitFor.isNotEmpty()) &&
                                    (n > 3000 ||
                                        (job.initJs.isNotEmpty() && n > 0))) {
                                    // Keep the diag-carrying
                                    // full-probe text for the
                                    // timeout/watchdog return;
                                    // a lite poll must not
                                    // overwrite it.
                                    val keepDiag =
                                        job.initJs.contains("slopOut") &&
                                            !html.contains("DIAG[") &&
                                            (lastHtml?.contains("DIAG[")
                                                == true)
                                    if (!keepDiag) lastHtml = html
                                    if (n == lastLen) stable++
                                    else { stable = 0; lastLen = n }
                                    val ready = job.waitFor.isEmpty() ||
                                        html.contains(job.waitFor)
                                    if (ready && stable >= 1) {
                                        end(html)
                                        return@evaluateJavascript
                                    }
                                }
                            }
                        } catch (e: Exception) { }
                        // Ai Slop capture poll is tighter: the
                        // result seats in #slopOut the moment it
                        // arrives, a 700ms poll adds dead time to
                        // every image. Other jobs unchanged.
                        hpUi.postDelayed({ poll() },
                            if (job.initJs.contains("slopOut")) 350L else 700L)
                    }
                } catch (e: Exception) { end(null) }
            }
            if (job.html.isNotEmpty()) {
                v.loadDataWithBaseURL(job.baseUrl, job.html,
                    "text/html", "utf-8", null)
            } else if (job.initJs.isNotEmpty()) {
                // Drop the app-identifying X-Requested-With header
                // on the main frame (a plain WebView tell for
                // Turnstile/Cloudflare); subresources are unchanged.
                v.loadUrl(job.url, mapOf("X-Requested-With" to ""))
            } else {
                v.loadUrl(job.url)
            }
            hpUi.postDelayed({ poll() },
                if (job.initJs.contains("slopOut")) 400L else 1200L)
        } catch (e: Exception) { end(null) }
    }

    private fun netType(): String {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE)
            as? ConnectivityManager ?: return "Offline"
        val caps = try {
            cm.getNetworkCapabilities(cm.activeNetwork)
        } catch (e: Exception) { null } ?: return "Offline"
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "Wi-Fi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "Ethernet"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "VPN"
            else -> "Mobile"
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Full-screen readers (manga/photo, Ruposh 2027-01-01):
        // let the window draw into the display-cutout area.
        // The default cutout mode letterboxes a black strip at
        // the top in immersive mode on punch-hole phones, even
        // with the status bar hidden. Short-edges only extends
        // into the cutout on the short side; normal tabs keep
        // their status bar and SafeArea layout unchanged.
        if (Build.VERSION.SDK_INT >= 28) {
            val attrs = window.attributes
            attrs.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams
                    .LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            window.attributes = attrs
        }
        useFastestRefresh()
    }

    override fun onResume() {
        super.onResume()
        // Back from the Verify browser (BrowserActivity):
        // flush its Cloudflare clearance to disk at once so
        // the trailer/JAV refetch and later sessions keep it.
        try {
            android.webkit.CookieManager.getInstance().flush()
        } catch (e: Exception) { }
        try { useFastestRefresh() } catch (e: Exception) { }
        // WAITING_WIFI downloads hold no service/locks while waiting;
        // app resume is one of their wake-up checks (the network
        // callback in Downloads is the other). No-op on mobile data.
        try { Downloads.resumeWaiting() } catch (e: Exception) { }
    }

    override fun onDestroy() {
        // A throw here skipped super.onDestroy (leaked engine).
        try { chat?.stop() } catch (e: Exception) { }
        // Pending picker futures must not outlive the activity.
        openResult = null; fileResult = null; fileText = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun useFastestRefresh() {
        if (Build.VERSION.SDK_INT < 23) return
        // defaultDisplay/mode are platform types: a null here
        // crashed onCreate/onResume before Flutter even drew.
        try {
        val display = windowManager.defaultDisplay ?: return
        val now = display.mode
        val best = display.supportedModes
            .filter { it.physicalWidth == now.physicalWidth && it.physicalHeight == now.physicalHeight }
            .maxByOrNull { it.refreshRate } ?: return
        val params = window.attributes
        params.preferredDisplayModeId = best.modeId
        window.attributes = params
        } catch (e: Exception) { /* refresh rate is a bonus only */ }
    }
}

/**
 * The one ExoPlayer shared by the mini watch page and the main
 * player (Ruposh 2026-12-24): expanding the mini hands THIS
 * instance to PlayerActivity — same stream, same buffer, exact
 * position, no reload — and coming back reattaches it to the
 * mini texture. Only the mini page registers here (creation
 * param shared=true); reels/shorts keep their own players.
 */
object SharedMiniPlayer {
    var player: ExoPlayer? = null
    var url: String = ""
    var owner: InlineVideoView? = null
    var inMain: Boolean = false
    // Where the main player left it (server may have switched).
    var returnUrl: String = ""
    var returnPosMs: Long = 0L
    var returnPlaying: Boolean = false
    // Main-player Next/Prev episode request (0 = none):
    // PlayerActivity finishes, mini resolves this episode.
    var pendingEpSeason: Int = 0
    var pendingEpEpisode: Int = 0

    fun restoreToMini() {
        inMain = false
        owner?.reattachShared()
    }

    fun clearIf(p: ExoPlayer?) {
        if (player === p) {
            player = null; url = ""; owner = null; inMain = false
            returnUrl = ""; returnPosMs = 0L; returnPlaying = false
            pendingEpSeason = 0; pendingEpEpisode = 0
        }
    }
}

/**
 * Reel disk cache + preloader (JAV Shorts, Ruposh 2026-12-24):
 * the next 2-3 reels' HLS manifest + first segments are written
 * into a shared SimpleCache before the swipe, and the inline
 * player reads through the same cache — swipe = instant play,
 * no buffering spinner. Cache is size-capped LRU, app cache dir.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
object ReelCache {
    @Volatile private var cache: SimpleCache? = null
    private val inFlight = java.util.Collections.synchronizedSet(HashSet<String>())
    // One preload worker, not three: 3 reels x 12 highest-variant
    // segments in parallel saturated the 50 Mbps line and starved
    // the reel actually playing (frame freeze while swiping).
    private val exec = java.util.concurrent.Executors.newSingleThreadExecutor()
    // Exclusive window preload state: the wanted set of the
    // latest window call. Queued window warms check it before
    // starting (stale ones skip instantly, so the new next-1
    // is never stuck behind them), and the in-flight window
    // writer is cancelled when its url leaves the window.
    // Legacy JAV Shorts preloads are never superseded.
    @Volatile private var windowWanted: Set<String> = emptySet()
    @Volatile private var activeWriter: CacheWriter? = null
    @Volatile private var activeUrl: String = ""
    @Volatile private var activeWindow: Boolean = false
    // The inline reel on screen right now is buffering: its
    // stream gets the whole line, window warms wait (bounded)
    // instead of competing. Owner-tokened so a disposing old
    // page cannot clear the new page's buffering flag.
    @Volatile private var bufferingOwner: Any? = null
    @Volatile var inlineBuffering: Boolean = false
        private set

    fun setInlineBuffering(owner: Any, buffering: Boolean) {
        synchronized(this) {
            if (buffering) {
                bufferingOwner = owner
                inlineBuffering = true
            } else if (bufferingOwner === owner) {
                bufferingOwner = null
                inlineBuffering = false
            }
        }
    }

    fun get(context: Context): SimpleCache =
        cache ?: synchronized(this) {
            cache ?: SimpleCache(
                java.io.File(context.cacheDir, "reel_cache"),
                LeastRecentlyUsedCacheEvictor(300L * 1024 * 1024),
                androidx.media3.database.StandaloneDatabaseProvider(context)
            ).also { cache = it }
        }

    /** DataSource factory reading/writing the reel cache. */
    fun factory(context: Context, upstream: DataSource.Factory): CacheDataSource.Factory =
        CacheDataSource.Factory()
            .setCache(get(context))
            .setUpstreamDataSourceFactory(upstream)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

    fun preload(context: Context, urls: List<String>, referer: String) {
        // Never compete with the main/mini video while it is still
        // buffering its first frames: preload is a luxury, the
        // playing stream gets the whole line. The next swipe's
        // preload call re-warms once playback is running.
        val main = SharedMiniPlayer.player
        if (main != null && main.playWhenReady &&
            main.playbackState == Player.STATE_BUFFERING) return
        if (inlineBuffering) return
        val app = context.applicationContext
        for (url in urls.take(2)) {
            if (!inFlight.add(url)) continue
            exec.execute {
                try { warm(app, url, referer) }
                catch (_: Exception) { }
                finally { inFlight.remove(url) }
            }
        }
    }

    /**
     * Exclusive reels (Ruposh 2026-12-27): warm the next 5
     * reels in queue order, first ~5 seconds each (HLS: whole
     * segments until 5s is covered; mp4: first 4MB), one
     * worker so the playing reel keeps the line. A new call
     * supersedes the old window; an empty list cancels all
     * window warming (leaving reels). The inline player reads
     * the same cache (reelCache creation param), so warmed
     * bytes are the bytes it plays first — no fake preload.
     */
    fun preloadWindow(context: Context,
                      items: List<Pair<String, String>>) {
        windowWanted = items.map { it.first }.toSet()
        if (activeWindow && activeUrl !in windowWanted) {
            try { activeWriter?.cancel() } catch (_: Exception) { }
        }
        val app = context.applicationContext
        for ((url, referer) in items) {
            if (!inFlight.add(url)) continue
            exec.execute {
                try {
                    // Current reel buffering gets the line
                    // first: wait bounded, then warm only if
                    // it recovered and this is still wanted.
                    var waited = 0
                    while (inlineBuffering && url in windowWanted &&
                        waited < 15000) {
                        Thread.sleep(250)
                        waited += 250
                    }
                    if (url in windowWanted && !inlineBuffering) {
                        warm(app, url, referer, window = true)
                    }
                } catch (_: Exception) { }
                finally { inFlight.remove(url) }
            }
        }
    }

    private fun httpFactory(referer: String, url: String): DataSource.Factory {
        val clean = ScopedHttpDataSourceFactory.cleanReferer(referer)
        return ScopedHttpDataSourceFactory(
            "Mozilla/5.0 (Linux; Android 13; RMX3363) " +
                "AppleWebKit/537.36 (KHTML, like Gecko) " +
                "Chrome/124.0 Mobile Safari/537.36",
            if (clean != null) mapOf("Referer" to clean) else emptyMap(),
            setOfNotNull(ScopedHttpDataSourceFactory.hostOf(url),
                ScopedHttpDataSourceFactory.hostOf(clean)))
    }

    private fun cacheOne(context: Context, url: String, referer: String,
                         byteCap: Long = Long.MAX_VALUE,
                         window: Boolean = false) {
        val ds = factory(context, httpFactory(referer, url)).createDataSource()
        // Window warms are byte-capped: an mp4 reel must never
        // download whole just to preload its first seconds.
        // The player serves the cached prefix through
        // CacheDataSource and fetches the rest upstream.
        val spec = if (byteCap == Long.MAX_VALUE) {
            DataSpec(android.net.Uri.parse(url))
        } else {
            DataSpec.Builder().setUri(android.net.Uri.parse(url))
                .setPosition(0).setLength(byteCap).build()
        }
        val writer = CacheWriter(ds, spec, ByteArray(128 * 1024), null)
        activeWriter = writer
        activeUrl = url
        activeWindow = window
        try { writer.cache() } finally {
            if (activeWriter === writer) {
                activeWriter = null
                activeUrl = ""
                activeWindow = false
            }
        }
    }

    private fun fetchText(url: String, referer: String): String {
        val conn = java.net.URL(url).openConnection() as java.net.HttpURLConnection
        conn.connectTimeout = 8000
        conn.readTimeout = 8000
        conn.setRequestProperty("User-Agent",
            "Mozilla/5.0 (Linux; Android 13; RMX3363) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36")
        if (referer.isNotEmpty()) conn.setRequestProperty("Referer", referer)
        return conn.inputStream.bufferedReader().use { it.readText() }
    }

    private fun warm(context: Context, url: String, referer: String,
                     window: Boolean = false) {
        // ~5s of a high-bitrate reel; also the per-segment cap
        // so one long HLS segment cannot blow the window up.
        val cap = if (window) 4L * 1024 * 1024 else Long.MAX_VALUE
        if (!url.contains(".m3u8")) {
            cacheOne(context, url, referer, cap, window); return
        }
        // Cache the manifest itself, then the first segments of
        // the highest-bandwidth variant (first ~30s of the reel).
        cacheOne(context, url, referer, Long.MAX_VALUE, window)
        var playlistUrl = url
        var body = fetchText(url, referer)
        if (body.contains("#EXT-X-STREAM-INF")) {
            var bestBw = -1L
            var best: String? = null
            var pendingBw = 0L
            for (line in body.lines()) {
                val t = line.trim()
                if (t.startsWith("#EXT-X-STREAM-INF")) {
                    pendingBw = Regex("BANDWIDTH=(\\d+)").find(t)
                        ?.groupValues?.get(1)?.toLongOrNull() ?: 0L
                } else if (t.isNotEmpty() && !t.startsWith("#")) {
                    if (pendingBw >= bestBw) { bestBw = pendingBw; best = t }
                    pendingBw = 0L
                }
            }
            if (best != null) {
                playlistUrl = java.net.URL(java.net.URL(url), best).toString()
                cacheOne(context, playlistUrl, referer,
                    Long.MAX_VALUE, window)
                body = fetchText(playlistUrl, referer)
            }
        }
        var n = 0
        var coveredSec = 0.0
        var pendingSec = 0.0
        for (line in body.lines()) {
            val t = line.trim()
            if (t.startsWith("#EXTINF:")) {
                pendingSec = t.removePrefix("#EXTINF:")
                    .substringBefore(",").toDoubleOrNull() ?: 0.0
                continue
            }
            if (t.isEmpty() || t.startsWith("#")) continue
            // Legacy JAV Shorts: first 6 segments (~24-60s).
            // Window: whole segments until ~5s is covered
            // (usually 1-2), never an unbounded run; a
            // playlist without EXTINF stops after 2.
            if (window) {
                if (coveredSec >= 5.0) break
                if (coveredSec <= 0.0 && n >= 2) break
            } else if (n >= 6) break
            n++
            coveredSec += pendingSec
            pendingSec = 0.0
            try {
                cacheOne(context,
                    java.net.URL(java.net.URL(playlistUrl), t).toString(),
                    referer, cap, window)
            } catch (_: Exception) { }
            // Scrolled past mid-warm: stop fetching segments
            // for a reel nobody is heading to any more.
            if (window && url !in windowWanted) break
        }
    }
}

/**
 * Inline reel video factory (86 JAV Shorts / 92 Wetreel-Reddit).
 * Creation params: url, referer, muted, loop. Per-view channel
 * "onair/inline_<id>": play / pause / setMuted / seekTo / state
 * (positionMs, durationMs, playing, buffering, error).
 */
class InlineVideoFactory(
    private val messenger: BinaryMessenger,
    private val screen: android.app.Activity) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        @Suppress("UNCHECKED_CAST")
        val params = args as? Map<String, Any?> ?: emptyMap()
        return InlineVideoView(context, screen, messenger, viewId, params)
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class InlineVideoView(
    context: Context,
    private val screen: android.app.Activity,
    messenger: BinaryMessenger,
    viewId: Int,
    params: Map<String, Any?>,
) : PlatformView {
    private val root = FrameLayout(context).apply { setBackgroundColor(Color.BLACK) }
    private val texture = TextureView(context)
    private var player: ExoPlayer? = null
    private var error = ""
    // Main mini player: subtitles (stream tracks, search, AI translate).
    private val subView = androidx.media3.ui.SubtitleView(context)
    private val subs = ExternalSubs(screen, { player }, { subView })
    private var subPicker: ((Int) -> Unit)? = null
    // Aspect modes: "fit" = actual ratio letterboxed on black
    // (reels per Ruposh 2026-12-27, mini player), "fill" =
    // centre-crop (Exclusive feed 4:5 card), "stretch" = Drama
    // Rush. Creation param "aspect" sets it before first frame;
    // setAspect can still change it later. Default "fill" keeps
    // any caller that sends neither exactly as before.
    private var aspectMode = "fill"
    // Known video dimensions from creation params (Shorts API
    // metadata): preset the actual-ratio transform before the
    // first frame. 0 = unknown.
    private var expectedW = 0
    private var expectedH = 0
    private var disposed = false
    // Mini watch page only: this view's player is the shared
    // mini/main instance (see SharedMiniPlayer).
    private var sharedMini = false
    private var sharedUrl = ""
    private var listener: Player.Listener? = null
    private val channel = MethodChannel(messenger, "onair/inline_$viewId")

    init {
        root.addView(texture, FrameLayout.LayoutParams(-1, -1))
        root.addView(subView, FrameLayout.LayoutParams(-1, -1))
        val url = params["url"] as? String ?: ""
        val referer = params["referer"] as? String ?: ""
        // Per-stream headers from the resolver (UA/Cookie): the
        // scoped factory host-scopes credentials and drops junk,
        // same as the fullscreen player. Without this the mini
        // player fetched bare and gated CDNs answered 403.
        val extraHeaders = (params["headers"] as? Map<*, *>)
            ?.entries?.mapNotNull { (k, v) ->
                val name = k as? String ?: return@mapNotNull null
                val value = v as? String ?: return@mapNotNull null
                name to value
            }?.toMap() ?: emptyMap()
        val muted = params["muted"] as? Boolean ?: true
        val loop = params["loop"] as? Boolean ?: false // default OFF; reels pass true explicitly
        aspectMode = when (params["aspect"] as? String) {
            "fit", "stretch" -> params["aspect"] as String
            else -> "fill"
        }
        expectedW = (params["videoWidth"] as? Number)?.toInt() ?: 0
        expectedH = (params["videoHeight"] as? Number)?.toInt() ?: 0
        // No stretched first frame (Ruposh 2026-12-28 JAV
        // Shorts blink): the TextureView fills the screen with
        // an identity transform until applyCrop runs on the
        // real video size, so a landscape short rendered
        // fullscreen-stretched for ~1s then snapped to fit.
        // Keep it invisible (black root + Dart poster cover)
        // until the crop transform is actually applied;
        // "stretch" is the intended look, reveal at once.
        texture.alpha = if (aspectMode == "stretch") 1f else 0f
        sharedMini = params["shared"] as? Boolean ?: false
        sharedUrl = url
        // Returning from the main player on a different server:
        // the remounted mini view adopts the shared player as-is
        // (buffer/position untouched) instead of building anew.
        // Only a genuine main->mini return adopts: returnUrl set
        // by PlayerActivity AND the shared player really on
        // that stream. A fresh mini page never steals a player.
        val adopt = if (sharedMini) SharedMiniPlayer.player
            ?.takeIf {
                SharedMiniPlayer.returnUrl == url &&
                    SharedMiniPlayer.url == url
            } else null
        if (adopt != null) {
            player = adopt
            SharedMiniPlayer.owner = this
            SharedMiniPlayer.url = url
            SharedMiniPlayer.inMain = false
            SharedMiniPlayer.returnUrl = ""
            adopt.setVideoTextureView(texture)
            adopt.volume = if (muted) 0f else 1f
            adopt.repeatMode =
                if (loop) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
            listener = sharedListener(adopt)
            adopt.addListener(listener!!)
            texture.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                revealWithCrop(player?.videoSize)
            }
            revealWithCrop(adopt.videoSize)
        } else if (url.startsWith("http://") || url.startsWith("https://")) {
          // ExoPlayer build/setup can throw (no codec/provider):
          // platform-view creation must degrade to the error chip
          // Dart already shows, not crash the reel page.
          try {
            // Same scoped factory as the player: a malformed referer
            // is dropped, an https page referer is origin-reduced
            // on a cleartext stream, credentials never enter here.
            val cleanReferer = ScopedHttpDataSourceFactory.cleanReferer(referer)
            val http = ScopedHttpDataSourceFactory(
                "Mozilla/5.0 (Linux; Android 13; RMX3363) " +
                    "AppleWebKit/537.36 (KHTML, like Gecko) " +
                    "Chrome/124.0 Mobile Safari/537.36",
                (if (cleanReferer != null) mapOf("Referer" to cleanReferer)
                else emptyMap()) + extraHeaders,
                setOfNotNull(ScopedHttpDataSourceFactory.hostOf(url),
                    ScopedHttpDataSourceFactory.hostOf(cleanReferer)))
            // JAV Shorts: read through the preloaded reel cache
            // and start on a small buffer (fast first frame, deep
            // buffer behind it) so swipes do not buffer.
            val reelCache = params["reelCache"] as? Boolean ?: false
            val dsFactory: DataSource.Factory = if (reelCache) {
                ReelCache.factory(context, DefaultDataSource.Factory(context, http))
            } else {
                DefaultDataSource.Factory(context, http)
            }
            val p = ExoPlayer.Builder(context)
                // Decoder fallback: first-choice decoder failing
                // (HEVC profile this phone rejects) left audio
                // playing on a black screen with no error.
                .setRenderersFactory(
                    DefaultRenderersFactory(context)
                        .setEnableDecoderFallback(true))
                .setLoadControl(
                    DefaultLoadControl.Builder()
                        // Mini was 50 s min=max + 2.5 s to first
                        // frame + 5 s rebuffer: black 0:00/0:00 for
                        // seconds, then a long freeze per dip.
                        // Start on ~0.8 s, buffer 15-60 s ahead,
                        // time thresholds over byte thresholds.
                        .setBufferDurationsMs(
                            if (reelCache) 10000 else 12000,
                            20000,
                            if (reelCache) 500 else 800,
                            if (reelCache) 1500 else 2500)
                        // Mini player: hard 32 MB cap. With time
                        // over size, 1080p buffers grew until the
                        // app was killed (crash).
                        .setTargetBufferBytes(
                            if (reelCache) C.LENGTH_UNSET else 32 shl 20)
                        .setPrioritizeTimeOverSizeThresholds(reelCache)
                        .setBackBuffer(0, false)
                        .build())
                .setMediaSourceFactory(
                    DefaultMediaSourceFactory(dsFactory))
                .build()
            player = p
            if (sharedMini) {
                // A stale shared player from an earlier mini page
                // must not leak beside this one.
                SharedMiniPlayer.player?.takeIf { it !== p }
                    ?.let { old ->
                        try { old.release() } catch (_: Exception) { }
                    }
                SharedMiniPlayer.player = p
                SharedMiniPlayer.url = url
                SharedMiniPlayer.owner = this
                SharedMiniPlayer.inMain = false
                SharedMiniPlayer.returnUrl = ""
            }
            // Subtitles start Off, like the old player. Reels
            // (reelCache) force the highest supported bitrate so a
            // multi-rendition short never starts on a low variant
            // (preload already warms the highest variant).
            p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                .apply { if (reelCache) setForceHighestSupportedBitrate(true) }
                .build()
            p.setVideoTextureView(texture)
            p.repeatMode = if (loop) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
            p.volume = if (muted) 0f else 1f
            listener = sharedListener(p)
            p.addListener(listener!!)
            texture.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                revealWithCrop(player?.videoSize)
            }
            val item = MediaItem.Builder().setUri(url)
                .apply {
                    ScopedHttpDataSourceFactory.mediaMimeType(url)
                        ?.let { setMimeType(it) }
                }.build()
            // Adaptive YouTube row (video-only url + audioUrl):
            // merge the two tracks like the old app, else silent.
            val audioUrl = params["audioUrl"] as? String ?: ""
            if (audioUrl.startsWith("https://")) {
                val dsFactory = DefaultDataSource.Factory(context, http)
                p.setMediaSource(
                    androidx.media3.exoplayer.source.MergingMediaSource(
                        DefaultMediaSourceFactory(dsFactory)
                            .createMediaSource(item),
                        androidx.media3.exoplayer.source.ProgressiveMediaSource
                            .Factory(dsFactory)
                            .createMediaSource(
                                MediaItem.Builder().setUri(audioUrl).build())))
            } else {
                p.setMediaItem(item)
            }
            p.prepare()
            p.playWhenReady = true // muted autoplay, like Javtiful/RedGIFs
          } catch (e: Exception) {
            error = "player-init"
            try { player?.release() } catch (_: Exception) { }
            player = null
          }
        } else {
            error = "bad-url"
        }
        channel.setMethodCallHandler { call, result ->
            // A call already in flight when dispose() released the
            // player must not command the released ExoPlayer.
            if (disposed) { result.success(null); return@setMethodCallHandler }
            try {
            val p = player
            when (call.method) {
                // Mini -> main: detach the texture surface (the
                // main PlayerView takes it), keep playing.
                "handoff" -> {
                    if (sharedMini && p != null) {
                        SharedMiniPlayer.player = p
                        SharedMiniPlayer.url = sharedUrl
                        SharedMiniPlayer.owner = this
                        SharedMiniPlayer.inMain = true
                        try { p.clearVideoTextureView(texture) }
                        catch (_: Exception) { }
                    }
                    result.success(mapOf(
                        "positionMs" to
                            (p?.currentPosition?.coerceAtLeast(0L) ?: 0L),
                        "url" to sharedUrl))
                }
                // Main -> mini: same player back on this texture.
                "reattach" -> result.success(reattachShared())
                "play" -> { p?.play(); result.success(null) }
                "pause" -> { p?.pause(); result.success(null) }
                "setMuted" -> {
                    p?.volume = if (call.argument<Boolean>("muted") == true) 0f else 1f
                    result.success(null)
                }
                "setSpeed" -> {
                    val speed = call.argument<Number>("speed")?.toFloat() ?: 1f
                    p?.setPlaybackSpeed(speed.coerceIn(0.25f, 3f))
                    result.success(null)
                }
                "tracks" -> result.success(mapOf(
                    "audio" to trackList(C.TRACK_TYPE_AUDIO),
                    "video" to trackList(C.TRACK_TYPE_VIDEO),
                    "text" to trackList(C.TRACK_TYPE_TEXT),
                    "videoAuto" to (p?.trackSelectionParameters?.overrides?.values
                        ?.none { it.type == C.TRACK_TYPE_VIDEO } ?: true)))
                "selectTrack" -> {
                    selectTrack(call.argument<Int>("type") ?: 0,
                        call.argument<Int>("group") ?: -1,
                        call.argument<Int>("track") ?: -1)
                    result.success(null)
                }
                "setMirror" -> {
                    texture.scaleX = if (call.argument<Boolean>("on") == true) -1f else 1f
                    result.success(null)
                }
                "subOff" -> {
                    subs.clear()
                    selectTrack(C.TRACK_TYPE_TEXT, -1, -1)
                    subView.setCues(emptyList())
                    result.success(null)
                }
                "subTranslate" -> {
                    subs.translate(call.argument<String>("target") ?: "bn")
                    result.success(null)
                }
                "subSearch" -> {
                    val query = (call.argument<String>("query") ?: "").take(200)
                    val lang = call.argument<String>("lang") ?: "en"
                    kotlin.concurrent.thread {
                        val titles = try {
                            // Old app sources, all three.
                            val list = SubSearch.findAll(query, lang).first
                            screen.runOnUiThread {
                                subPicker = { i ->
                                    list.getOrNull(i)?.let { pick ->
                                        kotlin.concurrent.thread {
                                            try {
                                                val text = SubSearch.download(pick)
                                                screen.runOnUiThread { if (!disposed) subs.load(text) }
                                            } catch (_: Exception) { }
                                        }
                                    }
                                }
                            }
                            list.map { it.title + "\n" + it.sub }
                        } catch (_: Exception) { emptyList<String>() }
                        screen.runOnUiThread {
                            try { result.success(titles) } catch (_: Exception) { }
                        }
                    }
                }
                "subPick" -> {
                    subPicker?.invoke(call.argument<Int>("index") ?: -1)
                    result.success(null)
                }
                "subPickList" -> {
                    val idx = call.argument<List<Int>>("indices")
                        ?: emptyList()
                    // Old multi-select kept every download in a
                    // library; mini player holds one track, so
                    // the first selected is applied.
                    idx.firstOrNull()?.let { subPicker?.invoke(it) }
                    result.success(null)
                }
                "setEnhance" -> {
                    // Same matrix as PlayerActivity.enhance:
                    // contrast 1+.06/level, saturation 1+.12/level.
                    val level = (call.argument<Number>("level")?.toInt() ?: 0)
                        .coerceIn(0, 3)
                    if (level == 0) {
                        texture.setLayerPaint(null)
                    } else {
                        val contrast = 1f + 0.06f * level
                        val shift = 128f * (1f - contrast)
                        val matrix = ColorMatrix().apply {
                            setSaturation(1f + 0.12f * level)
                        }
                        matrix.postConcat(ColorMatrix(floatArrayOf(
                            contrast, 0f, 0f, 0f, shift,
                            0f, contrast, 0f, 0f, shift,
                            0f, 0f, contrast, 0f, shift,
                            0f, 0f, 0f, 1f, 0f)))
                        texture.setLayerPaint(Paint().apply {
                            colorFilter = ColorMatrixColorFilter(matrix)
                        })
                    }
                    texture.invalidate()
                    result.success(null)
                }
                "setAspect" -> {
                    aspectMode = when (call.argument<String>("mode")) {
                        "fit", "stretch" -> call.argument<String>("mode")!!
                        else -> "fill"
                    }
                    revealWithCrop(player?.videoSize)
                    result.success(null)
                }
                "seekTo" -> {
                    val ms = call.argument<Number>("positionMs")?.toLong() ?: 0L
                    val dur = p?.duration ?: 0L
                    p?.seekTo(if (dur > 0) ms.coerceIn(0L, dur) else ms.coerceAtLeast(0L))
                    result.success(null)
                }
                "state" -> result.success(mapOf(
                    "positionMs" to (p?.currentPosition?.coerceAtLeast(0L) ?: 0L),
                    "durationMs" to (p?.duration?.takeIf { it != C.TIME_UNSET }
                        ?.coerceAtLeast(0L) ?: 0L),
                    "playing" to (p?.isPlaying ?: false),
                    "buffering" to (p?.playbackState == Player.STATE_BUFFERING),
                    // Episode end for mini autoplay-next
                    // (Ruposh 2026-12-29); loop is off here.
                    "ended" to (p?.playbackState == Player.STATE_ENDED),
                    // Buffer still growing = slow, not dead: Dart's
                    // stall watchdog must not auto-next off it.
                    "bufferedMs" to (p?.bufferedPosition?.coerceAtLeast(0L)
                        ?: 0L),
                    // 0 while playing = black video (undecodable
                    // track); Dart auto-nexts to another server.
                    "videoWidth" to (p?.videoSize?.width ?: 0),
                    "videoHeight" to (p?.videoSize?.height ?: 0),
                    "error" to error))
                else -> result.notImplemented()
            }
            } catch (_: Exception) {
                try { result.success(null) } catch (_: Exception) { }
            }
        }
    }

    private fun trackList(type: Int): List<Map<String, Any>> {
        val out = ArrayList<Map<String, Any>>()
        val p = player ?: return out
        p.currentTracks.groups.forEachIndexed { g, group ->
            if (group.type != type) return@forEachIndexed
            for (t in 0 until group.length) {
                if (!group.isTrackSupported(t)) continue
                val f = group.getTrackFormat(t)
                val language = f.language?.takeIf { it != "und" }
                    ?.let { java.util.Locale.forLanguageTag(it).displayLanguage }
                out.add(mapOf("group" to g, "track" to t,
                    "label" to (f.label ?: language ?: "Track ${out.size + 1}"),
                    "height" to f.height.coerceAtLeast(0),
                    "selected" to group.isTrackSelected(t)))
            }
        }
        return out
    }

    /** track < 0: video/audio back to Auto, subtitles Off. */
    private fun selectTrack(type: Int, group: Int, track: Int) {
        val p = player ?: return
        val b = p.trackSelectionParameters.buildUpon().clearOverridesOfType(type)
        val g = p.currentTracks.groups.getOrNull(group)
        if (g != null && g.type == type && track in 0 until g.length) {
            b.setTrackTypeDisabled(type, false).addOverride(
                androidx.media3.common.TrackSelectionOverride(g.mediaTrackGroup, track))
            if (type == C.TRACK_TYPE_TEXT) subs.clear()
        } else if (type == C.TRACK_TYPE_TEXT) {
            b.setTrackTypeDisabled(type, true)
        }
        p.trackSelectionParameters = b.build()
    }

    /** Apply the crop for [size] (or the expected metadata
     *  size) and only then make the texture visible: the
     *  first visible frame is already at actual ratio. */
    private fun revealWithCrop(size: VideoSize?) {
        if (disposed) return
        val s = if (size != null && size.width > 0 && size.height > 0)
            size
        else if (expectedW > 0 && expectedH > 0)
            VideoSize(expectedW, expectedH)
        else null
        if (s != null && applyCrop(s)) texture.alpha = 1f
    }

    /** Center-crop (fill) the TextureView, vertical-reel style.
     *  True when the transform is on screen (laid out + sized). */
    private fun applyCrop(size: VideoSize): Boolean {
        if (disposed || size.width <= 0 || size.height <= 0) return false
        val vw = texture.width.toFloat()
        val vh = texture.height.toFloat()
        if (vw <= 0f || vh <= 0f) return false
        // Rotated video displays swapped; cropping by coded size
        // stretched a portrait reel the wrong way.
        val rotated = size.unappliedRotationDegrees == 90 ||
            size.unappliedRotationDegrees == 270
        // Pixel aspect ratio: anamorphic video displays wider
        // than its coded pixels; ignoring PAR squeezed it, so
        // "actual ratio" was not actual. Guard junk PAR values.
        val par = size.pixelWidthHeightRatio
            .takeIf { it.isFinite() && it in 0.25f..4f } ?: 1f
        val dispW = size.width * par
        val dispH = size.height.toFloat()
        val sw = if (rotated) dispH else dispW
        val sh = if (rotated) dispW else dispH
        if (aspectMode == "stretch") {
            try { texture.setTransform(Matrix()) } catch (_: Exception) { }
            return true
        }
        // "fit" letterboxes the whole frame; "fill" (reels and
        // Drama Rush 9:16/3:4 boxes) centre-crops to the box.
        val scale = if (aspectMode == "fit") minOf(vw / sw, vh / sh)
            else maxOf(vw / sw, vh / sh)
        // TextureView does NOT apply rotation metadata itself
        // (PlayerView does): a landscape-coded short with
        // unappliedRotationDegrees 90/270 played sideways. Rotate
        // the texture upright; after a 90/270 turn the scaled
        // footprint swaps axes, so sx/sy swap sw/sh too or the
        // crop aspect inverts. 180 keeps the normal scale.
        val deg = ((size.unappliedRotationDegrees % 360) + 360) % 360
        val sx = scale * (if (rotated) sh else sw) / vw
        val sy = scale * (if (rotated) sw else sh) / vh
        if (!sx.isFinite() || !sy.isFinite()) return false
        return try {
            texture.setTransform(Matrix().apply {
                setScale(sx, sy, vw / 2f, vh / 2f)
                if (deg != 0) postRotate(deg.toFloat(), vw / 2f, vh / 2f)
            })
            true
        } catch (_: Exception) { false }
    }

    override fun getView(): View = root

    private fun sharedListener(p: ExoPlayer): Player.Listener =
        object : Player.Listener {
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (!disposed) revealWithCrop(videoSize)
            }
            override fun onRenderedFirstFrame() {
                // Belt: size callback can race the first frame;
                // reveal only with the crop on, never stretched.
                if (!disposed) revealWithCrop(p.videoSize)
            }
            override fun onCues(
                cueGroup: androidx.media3.common.text.CueGroup) {
                if (!disposed &&
                    C.TRACK_TYPE_TEXT !in
                        p.trackSelectionParameters.disabledTrackTypes) {
                    subView.setCues(cueGroup.cues)
                }
            }
            override fun onPlayerError(e: PlaybackException) {
                if (!disposed) error = e.errorCodeName
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (!disposed && state == Player.STATE_READY) {
                    error = ""
                    revealWithCrop(p.videoSize)
                }
                if (!sharedMini) {
                    ReelCache.setInlineBuffering(this@InlineVideoView,
                        state == Player.STATE_BUFFERING &&
                            p.playWhenReady)
                }
            }
        }

    /** Reattach the shared player to this mini texture and
     *  report where the main player left it. No seek, no
     *  prepare: position and buffer are already correct. */
    fun reattachShared(): Map<String, Any> {
        // Main player could not adopt (queue filter moved the
        // index) and played its own player on another server:
        // report that server/position; Dart remounts the mini
        // there and resumes (the one fallback that rebuffers).
        if (sharedMini && SharedMiniPlayer.returnUrl.isNotEmpty() &&
            SharedMiniPlayer.returnUrl != sharedUrl &&
            SharedMiniPlayer.url != SharedMiniPlayer.returnUrl) {
            val out = mapOf<String, Any>(
                "url" to SharedMiniPlayer.returnUrl,
                "positionMs" to SharedMiniPlayer.returnPosMs,
                "playing" to SharedMiniPlayer.returnPlaying,
                "buffering" to false,
                "adopted" to false,
                "epSeason" to SharedMiniPlayer.pendingEpSeason,
                "epEpisode" to SharedMiniPlayer.pendingEpEpisode)
            SharedMiniPlayer.pendingEpSeason = 0
            SharedMiniPlayer.pendingEpEpisode = 0
            SharedMiniPlayer.returnUrl = ""
            SharedMiniPlayer.inMain = false
            return out
        }
        val p = if (sharedMini) SharedMiniPlayer.player ?: player
            else player
        if (p != null && sharedMini) {
            player = p
            SharedMiniPlayer.owner = this
            SharedMiniPlayer.inMain = false
            if (SharedMiniPlayer.returnUrl.isNotEmpty()) {
                sharedUrl = SharedMiniPlayer.returnUrl
                SharedMiniPlayer.url = sharedUrl
                SharedMiniPlayer.returnUrl = ""
            }
            try { p.setVideoTextureView(texture) } catch (_: Exception) { }
            // Mini never loops (Loop is main-player only, default
            // OFF): clear any repeat/pause-at-end the main
            // player left on the shared player.
            p.repeatMode = Player.REPEAT_MODE_OFF
            try { p.pauseAtEndOfMediaItems = false }
            catch (_: Exception) { }
            revealWithCrop(p.videoSize)
        }
        return mapOf(
            "url" to sharedUrl,
            "positionMs" to
                (p?.currentPosition?.coerceAtLeast(0L) ?: 0L),
            "playing" to (p?.isPlaying ?: false),
            "buffering" to (p?.playbackState == Player.STATE_BUFFERING),
            "adopted" to true,
            "epSeason" to SharedMiniPlayer.pendingEpSeason.also {
                SharedMiniPlayer.pendingEpSeason = 0 },
            "epEpisode" to SharedMiniPlayer.pendingEpEpisode.also {
                SharedMiniPlayer.pendingEpEpisode = 0 })
    }

    override fun dispose() {
        if (disposed) return
        disposed = true
        ReelCache.setInlineBuffering(this, false)
        // Shared player outlives this view; drop only our ears.
        try {
            listener?.let { player?.removeListener(it) }
        } catch (_: Exception) { }
        listener = null
        subs.clear()
        channel.setMethodCallHandler(null)
        // Shared player alive in the main player (or adopted by
        // the remounted mini view): disposing this view must
        // never stop/release it.
        if (sharedMini && player != null &&
            SharedMiniPlayer.player === player &&
            (SharedMiniPlayer.inMain ||
                SharedMiniPlayer.owner !== this)) {
            if (SharedMiniPlayer.owner === this) {
                SharedMiniPlayer.owner = null
            }
            player = null
            root.removeAllViews()
            return
        }
        if (sharedMini) SharedMiniPlayer.clearIf(player)
        player?.let {
            // A throw here (codec already gone) crashed the swipe
            // that disposed the reel; each step is best-effort.
            try { it.stop() } catch (_: Exception) { }
            try { it.clearVideoTextureView(texture) } catch (_: Exception) { }
            try { it.release() } catch (_: Exception) { }
        }
        player = null
        root.removeAllViews()
    }
}

/**
 * FPS meter helper: a background thread pings the main thread. When the
 * ping is not answered in 600 ms, the main thread's stack is recorded, so
 * the meter can show what froze the app. Runs only while the meter is on.
 * "MessageQueue.nativePollOnce" on top means Flutter/Dart code (or the
 * engine) was busy, not Kotlin/Java code.
 */
object FreezeWatch {
    @Volatile private var thread: Thread? = null
    @Volatile private var text = ""
    @Volatile private var at = 0L

    fun report(): String {
        if (text.isEmpty()) return ""
        val ago = (android.os.SystemClock.uptimeMillis() - at) / 1000
        return "FREEZE " + text.replaceFirst("\n", " (" + ago + "s ago)\n")
    }

    fun start() {
        if (thread != null) return
        val looper = android.os.Looper.getMainLooper()
        val main = android.os.Handler(looper)
        val t = Thread {
            try {
                while (!Thread.currentThread().isInterrupted) {
                    val sent = android.os.SystemClock.uptimeMillis()
                    val pong = java.util.concurrent.CountDownLatch(1)
                    main.post { pong.countDown() }
                    if (!pong.await(600, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                        val stack = looper.thread.stackTrace
                        pong.await()
                        val now = android.os.SystemClock.uptimeMillis()
                        val ms = now - sent
                        // Longer than 30 s is the app sleeping in background.
                        if (ms < 30000) {
                            text = ms.toString() + "ms\n" + describe(stack)
                            at = now
                        }
                    }
                    Thread.sleep(200)
                }
            } catch (_: InterruptedException) { }
        }
        t.isDaemon = true
        thread = t
        t.start()
    }

    fun stop() {
        thread?.interrupt()
        thread = null
    }

    /** Top 5 calls, plus the first Onair call if it is further down. */
    private fun describe(stack: Array<StackTraceElement>): String {
        fun line(e: StackTraceElement) =
            e.className.substringAfterLast('.') + "." + e.methodName +
                (if (e.lineNumber > 0) ":" + e.lineNumber else "")
        val out = stack.take(5).map { line(it) }.toMutableList()
        stack.drop(5).firstOrNull { it.className.startsWith("com.onair") }
            ?.let { out.add("> " + line(it)) }
        return out.joinToString("\n")
    }
}
