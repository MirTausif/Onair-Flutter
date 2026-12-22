package com.onair.tv

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var chat: Chat? = null
    private var fileText: String? = null
    private var fileResult: MethodChannel.Result? = null
    private val saveRequest = 7301
    private var openResult: MethodChannel.Result? = null

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == Chat.REQUEST) chat?.onResult(data)
        if (requestCode == 7302) {
            val done = openResult
            openResult = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) done?.success(null)
            else Thread {
                val path = try {
                    val f = java.io.File(filesDir, "pl_${System.currentTimeMillis()}.m3u")
                    contentResolver.openInputStream(uri)!!.use { i -> f.outputStream().use { i.copyTo(it) } }
                    f.absolutePath
                } catch (e: Exception) { null }
                runOnUiThread { done?.success(path) }
            }.start()
        }
        if (requestCode == saveRequest) {
            val uri = data?.data
            var saved = false
            if (resultCode == RESULT_OK && uri != null) {
                try {
                    contentResolver.openOutputStream(uri)?.use {
                        it.write((fileText ?: "").toByteArray())
                        saved = true
                    }
                } catch (e: Exception) {
                    saved = false
                }
            }
            fileResult?.success(saved)
            fileResult = null
            fileText = null
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val prefs = getSharedPreferences("onair", Context.MODE_PRIVATE)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "onair")
        val c = Chat(this, channel).also { chat = it }
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "get" -> result.success(prefs.getString(call.argument<String>("key"), null))
                    "set" -> {
                        prefs.edit().putString(call.argument<String>("key"), call.argument<String>("value")).apply()
                        result.success(null)
                    }
                    "chatStart" -> { c.init(); c.start(); result.success(null) }
                    "chatStop" -> { c.stop(); result.success(null) }
                    "chatSignIn" -> { c.signIn(); result.success(null) }
                    "chatSignOut" -> { c.signOut(); result.success(null) }
                    "chatSend" -> { c.send(call.argument<String>("value")!!); result.success(null) }
                    "chatRename" -> { c.rename(call.argument<String>("value")!!); result.success(null) }
                    "chatDelete" -> { c.delete(call.argument<String>("value")!!); result.success(null) }
                    "update" -> c.latest(result)
                    "shows" -> c.shows(result)
                    "showSave" -> c.showSave(call.arguments<Map<String, Any>>()!!, result)
                    "showDelete" -> c.showDelete(call.argument<String>("id")!!, result)
                    "openLink" -> {
                        val link = android.net.Uri.parse(call.argument<String>("value"))
                        if (link.scheme == "https") startActivity(Intent(Intent.ACTION_VIEW, link))
                        result.success(null)
                    }
                    "netType" -> result.success(netType())
                    "storage" -> result.success(dataDir.walkTopDown().filter { it.isFile }.map { it.length() }.sum())
                    "openFile" -> {
                        if (openResult != null) result.success(null)
                        else {
                            openResult = result
                            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), 7302)
                        }
                    }
                    "saveFile" -> {
                        if (fileResult != null) result.success(false)
                        else {
                            fileText = call.argument<String>("value")
                            fileResult = result
                            startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE)
                                .setType("audio/x-mpegurl")
                                .putExtra(Intent.EXTRA_TITLE, "Onair-merged.m3u"), saveRequest)
                        }
                    }
                    "browse" -> {
                        startActivity(Intent(this, BrowserActivity::class.java)
                            .putExtra("url", call.argument<String>("url")))
                        result.success(null)
                    }
                    "downloads" -> {
                        startActivity(Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS))
                        result.success(null)
                    }
                    "play" -> {
                        startActivity(Intent(this, PlayerActivity::class.java)
                            .putStringArrayListExtra("urls", ArrayList(call.argument<List<String>>("urls")!!))
                            .putStringArrayListExtra("names", ArrayList(call.argument<List<String>>("names")!!))
                            .putExtra("index", call.argument<Int>("index") ?: 0))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun netType(): String {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return "Offline"
        return if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) "Wi-Fi" else "Mobile"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        useFastestRefresh()
    }

    override fun onResume() {
        super.onResume()
        useFastestRefresh()
    }

    @Suppress("DEPRECATION")
    private fun useFastestRefresh() {
        if (Build.VERSION.SDK_INT < 23) return
        val display = windowManager.defaultDisplay
        val now = display.mode
        val best = display.supportedModes
            .filter { it.physicalWidth == now.physicalWidth && it.physicalHeight == now.physicalHeight }
            .maxByOrNull { it.refreshRate } ?: return
        val params = window.attributes
        params.preferredDisplayModeId = best.modeId
        window.attributes = params
    }
}
