package com.onair.tv

import android.app.Activity
import android.app.AlertDialog
import android.app.DownloadManager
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
