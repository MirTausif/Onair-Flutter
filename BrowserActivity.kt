package com.onair.tv

import android.app.Activity
import android.app.AlertDialog
import android.app.DownloadManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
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
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout

class BrowserActivity : Activity() {
    private lateinit var web: WebView
    private lateinit var page: LinearLayout
    private var fullView: View? = null
    private var fullCallback: WebChromeClient.CustomViewCallback? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val address = EditText(this).apply {
            setSingleLine()
            hint = "Search or type address"
            setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY)
            imeOptions = EditorInfo.IME_ACTION_GO
            setSelectAllOnFocus(true)
        }
        web = WebView(this)
        web.settings.javaScriptEnabled = true
        web.settings.domStorageEnabled = true
        web.settings.allowFileAccess = false
        web.settings.allowContentAccess = false
        web.webViewClient = object : WebViewClient() {
            // Only web pages: links that try to open other apps are ignored.
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.url.scheme !in listOf("http", "https")

            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                address.setText(url)
            }

            override fun onPageFinished(view: WebView, url: String) {
                if (url.startsWith("http")) save("history", view.title ?: url, url)
            }
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onShowCustomView(view: View, callback: CustomViewCallback) {
                fullView = view
                fullCallback = callback
                page.visibility = View.GONE
                (window.decorView as ViewGroup).addView(view, FrameLayout.LayoutParams(-1, -1))
                view.setBackgroundColor(Color.BLACK)
            }

            override fun onHideCustomView() {
                leaveFullScreen()
            }
        }
        web.setDownloadListener { url, agent, disposition, mime, _ ->
            val name = URLUtil.guessFileName(url, disposition, mime)
            if (!url.startsWith("http")) {
                Toast.makeText(this, "এই ধরনের ফাইল নামানো যায় না", Toast.LENGTH_SHORT).show()
            } else AlertDialog.Builder(this)
                .setTitle("Download?")
                .setMessage(name)
                .setNegativeButton("Cancel", null)
                .setPositiveButton("Download") { _, _ -> download(url, agent, mime, name) }
                .show()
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
            fitsSystemWindows = true
            setBackgroundColor(Color.rgb(8, 8, 8))
            addView(bar)
            addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        setContentView(page)
        web.loadUrl(intent.getStringExtra("url") ?: "https://www.google.com")
    }

    private fun items(key: String): JSONArray =
        JSONArray(getSharedPreferences("browser", MODE_PRIVATE).getString(key, "[]"))

    // Newest first, no duplicates, at most 100.
    private fun save(key: String, title: String, url: String) {
        val old = items(key)
        val next = JSONArray().put(JSONObject().put("t", title).put("u", url))
        for (i in 0 until old.length()) {
            val item = old.getJSONObject(i)
            if (item.getString("u") != url && next.length() < 100) next.put(item)
        }
        getSharedPreferences("browser", MODE_PRIVATE).edit().putString(key, next.toString()).apply()
    }

    private fun showList(key: String, title: String) {
        val list = items(key)
        if (list.length() == 0) return toast("$title খালি")
        val names = Array(list.length()) { list.getJSONObject(it).getString("t") }
        AlertDialog.Builder(this)
            .setTitle(title)
            .setItems(names) { _, i -> web.loadUrl(list.getJSONObject(i).getString("u")) }
            .setNegativeButton("Close", null)
            .show()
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
        dialog.setOnDismissListener { web.clearMatches() }
        dialog.show()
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
        listOf(
            "Bookmark this page", "Bookmarks", "History", "Downloads", "Find in page",
            if (desktop) "Mobile site" else "Desktop site", "Copy page link",
            "Clear history and cookies",
        ).forEachIndexed { i, name -> popup.menu.add(0, i, i, name) }
        popup.setOnMenuItemClickListener {
            val url = web.url ?: ""
            when (it.itemId) {
                0 -> { save("bookmarks", web.title ?: url, url); toast("Bookmark হয়েছে") }
                1 -> showList("bookmarks", "Bookmarks")
                2 -> showList("history", "History")
                3 -> startActivity(Intent(DownloadManager.ACTION_VIEW_DOWNLOADS))
                4 -> find()
                5 -> {
                    desktop = !desktop
                    web.settings.userAgentString =
                        if (desktop) "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36"
                        else null
                    web.settings.useWideViewPort = desktop
                    web.settings.loadWithOverviewMode = desktop
                    web.reload()
                }
                6 -> {
                    (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager)
                        .setPrimaryClip(ClipData.newPlainText("link", url))
                    toast("Link copy হয়েছে")
                }
                7 -> AlertDialog.Builder(this)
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
                    .show()
            }
            true
        }
        popup.show()
    }

    private fun download(url: String, agent: String, mime: String?, name: String) {
        try {
            val request = DownloadManager.Request(Uri.parse(url))
                .setMimeType(mime)
                .setTitle(name)
                .addRequestHeader("User-Agent", agent)
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
            CookieManager.getInstance().getCookie(url)?.let { request.addRequestHeader("Cookie", it) }
            // Android 9 and older need a permission for the public folder.
            if (Build.VERSION.SDK_INT >= 29) request.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, name)
            else request.setDestinationInExternalFilesDir(this, Environment.DIRECTORY_DOWNLOADS, name)
            (getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager).enqueue(request)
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

    private fun leaveFullScreen() {
        val view = fullView ?: return
        fullView = null
        (window.decorView as ViewGroup).removeView(view)
        page.visibility = View.VISIBLE
        fullCallback?.onCustomViewHidden()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        when {
            fullView != null -> leaveFullScreen()
            web.canGoBack() -> web.goBack()
            else -> finish()
        }
    }

    override fun onPause() {
        web.onPause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        web.onResume()
    }

    override fun onDestroy() {
        web.destroy()
        super.onDestroy()
    }
}
