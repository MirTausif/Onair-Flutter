package com.onair.tv

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Outline
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RadialGradient
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.LayerDrawable
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.os.SystemClock
import android.speech.RecognizerIntent
import android.text.Editable
import android.text.InputType
import android.text.TextUtils
import android.text.TextWatcher
import android.view.Choreographer
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.ViewOutlineProvider
import android.view.ViewConfiguration
import android.view.animation.AccelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.view.animation.LinearInterpolator
import android.view.animation.OvershootInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.webkit.CookieManager
import androidx.webkit.ProfileStore
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.graphics.ColorUtils
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin


// Video links the browser looks for (HLS and common video files). Segments (.ts, .m4s) are ignored on purpose.
private val EXT_RE = Regex("\\.(m3u8|mp4|m4v|mkv|webm|mov|flv|3gp|mpd)(\\?|#|/|$)", RegexOption.IGNORE_CASE)

private fun isMediaUrl(u: String): Boolean = EXT_RE.containsMatchIn(u)

// Addresses that are never a video, so they are not checked with a Range probe
private val RANGE_SKIP = Regex("\\.(m4s|ts|aac|m4a|mp3|jpg|jpeg|png|gif|webp|svg|css|js|json|woff2?|ico|vtt|srt)(\\?|#|$)", RegexOption.IGNORE_CASE)

private fun kindOfUrl(u: String): String =
    EXT_RE.find(u)?.groupValues?.get(1)?.lowercase() ?: ""

/**
 * "Play Now" flow report: a short, time-stamped list of what happened on each website (page loaded, button pressed,
 * popup blocked, download seen, video seen, why it gave up). Shown in a window when no video was found.
 * Set SHOW to false to switch the window off.
 */
object PlayTrace {
    const val SHOW = true
    private val sb = StringBuilder()
    private val all = StringBuilder()
    @Volatile private var site = ""
    private var t0 = 0L
    @Volatile private var active = false
    @Volatile private var reported = false
    // #41: every Play Now run is a session; the report overlay is bound to it, so a
    // previous title's websites/events can never surface in the next title's report
    @Volatile var session = 0
        private set
    @Volatile var sessionLabel = ""
        private set
    private var lastBeginAt = 0L
    /** MainActivity dismisses any report box still open when a new session starts. */
    @Volatile var onNewSession: (() -> Unit)? = null
    /** The report box was actually shown: the next begin() starts a clean session.
        (finish() alone must not set this: begin()/snapshot() also call it mid-run.) */
    @Synchronized fun markReported() { reported = true }
    /** When something last happened on the hidden page (uptime ms): used to keep a busy page alive a little longer. */
    @Volatile var lastAt = 0L

    @Synchronized fun begin(name: String) {
        // a report that was already shown belongs to the previous run:
        // never bleed its websites/events into the next run's report.
        // Same for a run that ended long ago without a report (video played):
        // sites inside one run begin seconds apart, a new title minutes later.
        val nowMs = android.os.SystemClock.uptimeMillis()
        if (reported || (!active && lastBeginAt > 0L && nowMs - lastBeginAt > 180000L)) {
            all.setLength(0); siteNo = 0; reported = false; session++
            try { onNewSession?.invoke() } catch (_: Throwable) {}
        }
        lastBeginAt = nowMs
        sessionLabel = name.take(90)
        // the report of the previous website is kept (it was lost before when no report box was shown)
        if (sb.isNotEmpty()) finish("(এই সাইটের শেষ অবস্থা আলাদা করে ধরা পড়েনি — পরের সাইট শুরু হয়েছে; নিচের ধাপগুলো দেখুন)")
        sb.setLength(0)
        active = true
        t0 = android.os.SystemClock.uptimeMillis()
        lastAt = t0
        site = name
        add("START")
    }

    @Synchronized fun add(msg: String) {
        // player events fire all day (picture size, retries); outside an
        // active website run they must not append to a stale buffer with
        // a hours-old t0 (report showed +37595.4s, 2026-12-17)
        if (!active || t0 == 0L) return
        val elapsed = android.os.SystemClock.uptimeMillis() - t0
        if (elapsed < 0 || elapsed > 1800000L) return
        lastAt = android.os.SystemClock.uptimeMillis()
        if (sb.length > 6000) return
        val d = elapsed / 100
        sb.append('+').append(d / 10).append('.').append(d % 10).append("s ").append(msg.take(160)).append('\n')
    }

    private var siteNo = 0

    /** Closes the report of one website and returns the reports of all websites tried in this run (newest first). */
    @Synchronized fun finish(summary: String): String {
        siteNo++
        val lines = sb.toString().split('\n').filter { it.isNotBlank() }
        val ms = lines.map { it.substringAfter("s ", it) }
        val t = StringBuilder()
        t.append("██ ওয়েবসাইট #").append(siteNo).append("   ").append(site)
            .append("   (সেশন #").append(session).append(")").append('\n')
        t.append("সারাংশ: ").append(summary.replace("\n", "\n          ")).append("\n\n")
        t.append("কী সমস্যা হয়েছে:\n")
        val d = diagnose(ms, lines)
        for ((k, x) in d.withIndex()) t.append(if (k == 0) " ★ " else " • ").append(x).append('\n')
        t.append("\nধাপে ধাপে ঘটনা (সময় অনুযায়ী):\n").append(sb).append("\n\n")
        all.insert(0, t.toString())
        if (all.length > 60000) all.setLength(60000)
        sb.setLength(0)
        active = false
        return all.toString()
    }

    /** Turns the event lines of one website into plain sentences: what went wrong and the most likely reason. */
    private fun diagnose(ms: List<String>, lines: List<String>): List<String> {
        val out = ArrayList<String>()
        fun cnt(p: String) = ms.count { it.startsWith(p) }
        fun hosts(p: String) = ms.filter { it.startsWith(p) }.map { it.substringAfter("-> ").trim().take(40) }.distinct()
        val err = ms.firstOrNull { it.startsWith("PAGE ERROR") }
        val loaded = cnt("loaded ") > 0
        val human = ms.any { it == "human check appeared" }
        val noBtn = ms.any { it.contains("no button found") }
        val limit = ms.any { it.startsWith("step limit") }
        val refused = cnt("popup refused")
        val pBlocked = hosts("popup BLOCKED")
        val rBlocked = hosts("redirect BLOCKED")
        val seen = ms.filter { it.startsWith("video seen:") }
        val adSeen = seen.count { it.contains("[ad host]") }
        val realSeen = seen.size - adSeen
        val dl = ms.filter { it.startsWith("download event:") }
        val dlBad = dl.filter { it.contains("video=false") }
        val archive = ms.any { it.contains("archive / document") }
        val servers = cnt("pressed server button")
        val taps = cnt("finger tap")
        val noFrame = cnt("no player frame")
        val retries = cnt("no file came after")
        val steps = cnt("step: press")
        val played = ms.any { it.startsWith("play ") || it.startsWith("file is a video") }

        val pErr = ms.firstOrNull { it.startsWith("PLAYER ERROR") }
        val pStuck = ms.firstOrNull { it.startsWith("PLAYER STUCK") }
        if (pErr != null) out.add("ভিডিও লিংক পাওয়া গেছে, কিন্তু প্লেয়ার চালাতে পারেনি: " + pErr.removePrefix("PLAYER ERROR ") + " → সার্ভার লিংক ব্লক করছে (403) বা লিংক মেয়াদ শেষ।")
        if (pStuck != null) out.add("ভিডিও লিংক প্লেয়ারে গেছে, কিন্তু ২৫ সেকেন্ডেও চালু হয়নি: " + pStuck.removePrefix("PLAYER STUCK "))
        if (err != null) out.add("পেজটাই খোলেনি: " + err.removePrefix("PAGE ERROR ") + " → সাইট বন্ধ, ডোমেইন বদলেছে, নয়তো ইন্টারনেট/VPN সমস্যা।")
        else if (!loaded) out.add("পেজ লোড শেষ হয়নি (সময় শেষ) → সাইট খুব ধীর, অথবা অ্যাপকে ব্লক করছে।")
        if (human) out.add("Captcha / Cloudflare যাচাই এসেছিল → কেউ পাস না করলে সাইট এগোয় না।")
        if (rBlocked.isNotEmpty()) out.add("অ্যাপ " + rBlocked.size + "টা রিডাইরেক্ট আটকেছে: " + rBlocked.joinToString(", ") + " → এটা আসল ভিডিও-হোস্ট হলে ভুল করে আটকানো হচ্ছে।")
        if (pBlocked.isNotEmpty()) out.add("অ্যাপ " + pBlocked.size + "টা পপআপ আটকেছে: " + pBlocked.joinToString(", ") + " → এটা ফাইল/ভিডিও-হোস্ট হলে ভুল করে আটকানো হচ্ছে।")
        if (refused > 0) out.add("পেজ নতুন উইন্ডো খুলতে চেয়েছিল, কিন্তু আঙুল বা অ্যাপের ক্লিক ছাড়া হওয়ায় বাতিল হয়েছে (" + refused + " বার)।")
        if (noBtn) out.add("পেজে অ্যাপ চাপার মতো বাটন (Episode / Server / Download) খুঁজে পায়নি → এই সাইটের লেআউটের জন্য আলাদা নিয়ম লাগবে।")
        if (limit) out.add("ক্লিকের সীমা (৬টা) শেষ হয়ে গেছে, তবুও ভিডিও আসেনি।")
        if (loaded && steps == 0 && !noBtn) out.add("অ্যাপ কোনো বাটনই চাপেনি।")
        if (loaded && seen.isEmpty() && dl.isEmpty()) out.add("নেটওয়ার্কে কোনো ভিডিও লিংকই ধরা পড়েনি → প্লেয়ার অন্য সাইটের iframe-এ আছে, লিংক এনক্রিপ্টেড/টোকেনযুক্ত, অথবা Play বাটন চাপা হয়নি।")
        if (seen.isNotEmpty() && realSeen == 0) out.add("ধরা পড়া " + adSeen + "টা ভিডিও সবই বিজ্ঞাপনের হোস্টের → আসল ভিডিও আসেনি।")
        if (realSeen > 0 && !played) out.add("আসল ভিডিও লিংক ধরা পড়েছে (" + realSeen + "টা), কিন্তু প্লে শুরু হয়নি → সম্ভবত Quality-তালিকা না থাকায় অপেক্ষা করতে করতে সময় শেষ হয়েছে।")
        if (dlBad.isNotEmpty()) out.add("ডাউনলোড এসেছিল, কিন্তু ভিডিও নয়: " + dlBad[0].removePrefix("download event: ").take(90))
        if (archive) out.add("ডাউনলোড ফাইলটা zip / rar / pdf জাতীয়, ভিডিও নয়।")
        if (retries > 0) out.add("ডাউনলোড বাটনের পর ফাইল আসেনি; পেজ আবার চেষ্টা করেছে (" + retries + " বার)।")
        if (servers > 0) out.add("Server বাটন " + servers + " বার চাপা হয়েছে।")
        if (noFrame > 0) out.add("প্লেয়ারে ট্যাপ করতে পারেনি: প্লেয়ারের ফ্রেম পাওয়া যায়নি।")
        else if (taps > 0) out.add("প্লেয়ারে " + taps + " বার আঙুলের ট্যাপ করা হয়েছে।")
        val last = lines.lastOrNull()?.substringBefore("s ")?.removePrefix("+") ?: "0"
        if (out.none { !it.startsWith("Server বাটন") && !it.startsWith("প্লেয়ারে") })
            out.add(0, "স্পষ্ট কোনো ব্যর্থতার চিহ্ন নেই: কাজ চলতে চলতে সময় শেষ হয়ে গেছে।")
        out.add("মোট সময়: প্রায় " + last + " সেকেন্ড পর্যন্ত কাজ চলেছে।")
        return out
    }

    @Synchronized fun clearAll() { all.setLength(0); sb.setLength(0); siteNo = 0; active = false; reported = false }

    /** The final report of a whole Play Now run: the list of sources plus every website report so far (nothing is added or removed). */
    @Synchronized fun snapshot(head: String): String {
        if (sb.isNotEmpty()) finish("(এই সাইটটা চলার সময়েই সময় শেষ হয়েছে)")
        reported = true
        return head + "\n\n" + all.toString()
    }
}

/** Runs inside every page (and iframe): reports video addresses the page really uses. */
/** Reports to the app whether any <video>/<audio> of the page (or its frames) is audibly playing. */
private val BLOB_JS = """
(function(){
if(window.__onairBlobHook)return;
window.__onairBlobHook=1;
try{
var M=window.__obm={};
var c=URL.createObjectURL;
URL.createObjectURL=function(b){var u=c.apply(this,arguments);try{if(b instanceof Blob)M[u]=b}catch(e){}return u};
var r=URL.revokeObjectURL;
URL.revokeObjectURL=function(u){setTimeout(function(){try{delete M[u]}catch(e){}},120000);return r.apply(this,arguments)};
}catch(e){}
})();
"""

private val MEDIA_JS = """
(function(){
if(window.__onairMed)return;
window.__onairMed=1;
try{
  var B0=window.OnairBr;
  if(!B0||!B0.bg||B0.bg()){
    /* background play (like Brave): the page keeps believing it is on screen, so it does not pause itself */
    var P=Document.prototype;
    Object.defineProperty(P,'hidden',{configurable:true,get:function(){return false}});
    Object.defineProperty(P,'visibilityState',{configurable:true,get:function(){return 'visible'}});
    Object.defineProperty(P,'webkitHidden',{configurable:true,get:function(){return false}});
    Object.defineProperty(P,'webkitVisibilityState',{configurable:true,get:function(){return 'visible'}});
    try{document.hasFocus=function(){return true}}catch(e){}
    var kill=function(e){e.stopImmediatePropagation()};
    ['visibilitychange','webkitvisibilitychange'].forEach(function(n){
      document.addEventListener(n,kill,true);window.addEventListener(n,kill,true)});
  }
}catch(e){}
var fid=Math.random().toString(36).slice(2),last=null;
var lastInfo='';
function inf(){
  try{
    var B=window.OnairBr;if(!B||!B.info)return;
    var art='',m=/[?&]v=([A-Za-z0-9_-]{11})/.exec(location.search);
    if(location.hostname.indexOf('youtube.com')>-1&&m)art='https://i.ytimg.com/vi/'+m[1]+'/hqdefault.jpg';
    if(!art){var o=document.querySelector('meta[property="og:image"]');if(o&&o.content)art=o.content}
    if(!art){var v=document.querySelector('video[poster]');if(v&&v.poster)art=v.poster}
    try{art=new URL(art,location.href).href}catch(e){}
    var key=art+'|'+document.title;
    if(key!==lastInfo){lastInfo=key;B.info(art,location.hostname)}
  }catch(e){}
}
function st(){
  try{
    var l=document.querySelectorAll('video,audio'),p=false;
    for(var i=0;i<l.length;i++){var m=l[i];
      if(!m.paused&&!m.ended&&(m.readyState>2||last===true)&&!m.muted&&m.volume>0){p=true;break}}
    if(p)inf();
    if(p!==last){last=p;var B=window.OnairBr;if(B&&B.media)B.media(fid,p)}
  }catch(e){}
}
['play','playing','pause','ended','emptied','volumechange','waiting'].forEach(function(e){
  document.addEventListener(e,function(){setTimeout(st,60)},true)});
addEventListener('pagehide',function(){try{last=false;var B=window.OnairBr;if(B&&B.media)B.media(fid,false)}catch(e){}});
setInterval(st,2500);
})();
"""

// "Play Now" helper: goes through the plain steps of a download-style page (pick the episode, pick a quality, press the fast download button).
// It never solves a captcha or a human check: when one shows up it hands the page to the person.
private val STEP_JS = """
(function(S,E,Q,X){
try{
var key='__ostep:'+location.href;
if(window[key])return;window[key]=1;
/* hidden-browser mute (2026-12-05): this page runs in the hidden detection
   browser, so its audio must never reach the speaker (the /p/ player and video
   ads auto-played here, heard as cut-cut audio before the real video started).
   Mute every media element now and any added later. Muting never pauses
   playback, so stream detection (network + video tags) is unaffected; only
   the real player (ExoPlayer) is allowed to make sound. */
(function(){function _mm(e){try{if(e.muted!==true)e.muted=true;if(e.volume!==0)e.volume=0}catch(x){}}
try{[].slice.call(document.querySelectorAll('video,audio')).forEach(_mm)}catch(x){}
try{var _mo=new MutationObserver(function(_ms){_ms.forEach(function(_mu){[].slice.call(_mu.addedNodes||[]).forEach(function(_n){try{if(_n&&(_n.tagName==='VIDEO'||_n.tagName==='AUDIO'))_mm(_n);if(_n&&_n.querySelectorAll)_n.querySelectorAll('video,audio').forEach(_mm)}catch(x){}})})});_mo.observe(document.documentElement||document.body,{childList:true,subtree:true})}catch(x){}})();
var bad=/telegram|facebook|whatsapp|instagram|youtube|twitter|xcloud|vlc|join|share|unzip|how2|tutorial|advertis|zip/i;
function tx(e){return (e.innerText||e.textContent||'').replace(/\s+/g,' ').trim()}
function vis(e){var r=e.getBoundingClientRect();return r.width>8&&r.height>8}
function oaCodes(s){var out=[],m,re=/\b([a-z]{2,8})[-_]0*(\d{2,5})(?!\d)/gi;s=String(s||'').replace(/https?:\/\/[^\/\s]+/gi,' ');while((m=re.exec(s))){if(!/^(season|episode|part|vol|page|video|watch|search|genre|tag|category|dm)$/i.test(m[1]))out.push(m[1].toLowerCase()+'-'+(+m[2]))}return out}
var oaWant=oaCodes(document.title)[0]||oaCodes(location.pathname)[0]||'';
function oaBad(e){var t=tx(e),h=e.getAttribute('href')||'';
 try{if(e.closest&&e.closest('[class*="related" i],[id*="related" i],[class*="recommend" i],[class*="similar" i],[class*="suggest" i]'))return true}catch(x){}
 var cs=oaCodes(t).concat(oaCodes(h));
 for(var i=0;i<cs.length;i++)if(oaWant&&cs[i]!==oaWant)return true;
 if(!oaWant&&cs.length&&t.length>25)return true;
 if(E>0)return false;
 if(h&&h.charAt(0)!=='#'&&!/^javascript/i.test(h)){try{var u=new URL(h,location.href);if(u.host===location.host&&u.pathname!==location.pathname&&!/hubcloud|gamerxyt|savelinks|kdlinks|katdrama/i.test(location.hostname))return true}catch(x){}}
 if(t.length>40&&e.querySelector&&e.querySelector('img'))return true;
 return false}
function cand(root){return [].slice.call(root.querySelectorAll('a[href],button,[role=button]')).filter(function(e){return vis(e)&&!e.disabled&&!bad.test(tx(e))&&!bad.test(e.getAttribute('href')||'')&&!oaBad(e)})}
function qOf(e){var t=tx(e),m=/(2160|1080|720|480|360)\s*p/i.exec(t);if(m)return +m[1];if(/4k/i.test(t))return 2160;return 0}
function human(){if(/^(just a moment|attention required|security check|checking your browser)/i.test(document.title||''))return true;var b=(document.body&&document.body.innerText)||'';return !!document.querySelector('iframe[src*=recaptcha],iframe[src*=hcaptcha],iframe[src*=turnstile],.g-recaptcha,.cf-turnstile,#challenge-form')||/verify (that )?you are (a )?human|are you human/i.test(b)}
function pickQ(list){var pref=(Q>0?[Q]:[]).concat([1080,720,2160]).filter(function(p){return X.indexOf(p)<0});for(var i=0;i<pref.length;i++){for(var j=0;j<list.length;j++){if(list[j].q===pref[i])return list[j].e}}if(X.length)return null;return list.length?list[0].e:null}
function nz(u){u=u.split('#')[0];while(u.charAt(u.length-1)==='/')u=u.slice(0,-1);return u}
function isCur(e){var c=' '+((e.className&&e.className.baseVal!==undefined)?e.className.baseVal:e.className)+' ';if(/ (active|activ|current|playing|selected) /i.test(c)&&document.querySelector('iframe,video,#player'))return true;var h=e.getAttribute('href')||'';if(!h||h.charAt(0)==='#'||/^javascript/i.test(h))return false;try{return nz(new URL(h,location.href).href)===nz(location.href)}catch(x){return false}}
/* post navigation ("Next → <other title>", "← Previous") and related links
   also carry an episode number in their href/text (Aagmaal 2026-12-05: the
   stepper pressed NEXT and left Chandani Rat for Chintu Ki Masti, then Dum
   Maro Dum) — they are never the wanted episode of THIS title. */
function isNav(e){var t=tx(e);if(/^\s*(next|prev|previous)\b/i.test(t))return true;try{var c=e.closest?e.closest('[class*="post-nav" i],[class*="post-navigation" i],[class*="nav-links" i],[class*="navigation" i]'):null;if(c)return true}catch(x){}return false}
function playBtn(){var l=[].slice.call(document.querySelectorAll('#player .player-btn,#player .media-btn,#player [class*="play" i],.player [class*="play" i],.video-player [class*="play" i],.vjs-big-play-button,.jw-icon-display')).filter(function(e){var r=e.getBoundingClientRect();return vis(e)&&r.width>=28&&r.height>=28&&tx(e).length<20&&!bad.test(tx(e))&&!e.getAttribute('data-oa-st')});return l.length?l[0]:null}
// animesuge-style: the episode numbers are split in ranges (001-100, 101-200 ...); open the list and pick the range that holds episode E
function rangeEl(){
 var RR=/^0*(\d+)\s*[-\u2013\u2014~]\s*0*(\d+)$/;
 var l=[].slice.call(document.querySelectorAll('button,a,li,div,span,option,[role=button],[role=option]')).filter(function(e){var t=tx(e);return t.length<=14&&RR.test(t)&&vis(e)&&![].some.call(e.children,function(c){return RR.test(tx(c))})});
 var free=l.filter(function(e){return +(e.getAttribute('data-oa-rg')||0)<2});
 var hit=free.filter(function(e){var m=RR.exec(tx(e));return E>=+m[1]&&E<=+m[2]});
 var r=hit.length?hit[0]:(free.length?free[0]:null);
 if(r)r.__oaRg=1;
 return r;
}
function find(){
 // savelinks.me (MLSBD gateway, 2026-12-05): the page lists file-host mirror
 // links as plain anchors — none matches any press pattern below, so the
 // helper used to give up here ("no button found"). Follow the first
 // untried mirror instead, in preference order (gdxfiles Watch Online
 // player first). Hosts are matched by substring, never hard-coded:
 // mirror subdomains/TLDs rotate (new2/new3, .dev/.vip, .lat/.baby).
 // kdlinks.lol (KatDrama quality archive, 2026-12-15): the page lists one
 // file-host group per episode (HubCloud first, then GDFlix variants).
 // Pick the wanted episode's group, HubCloud first (GDFlix answered
 // Cloudflare 403 from the VM; HubCloud chain verified live, FSL direct
 // 206 seekable), GDFlix fallback, untried links only so a failed mirror
 // advances to the next host in the same episode group.
 if(/kdlinks\.|katdrama\./i.test(location.hostname)){
  var _files=[].slice.call(document.querySelectorAll('a[href^="http"]')).filter(function(a){return vis(a)&&/hubcloud|gdflix|gdxfiles|gdtot|filepress|vcloud|fastdl|hubdrive|drive\.google/i.test(a.hostname||'')&&!/\/packs?\//i.test(a.pathname||'')&&!/\b(zip|pack|batch|complete)\b/i.test(tx(a))});
  if(_files.length){
   var _groups=[],_cur=null;
   _files.forEach(function(a){if(/hubcloud/i.test(a.hostname||'')||!_cur){_cur=[];_groups.push(_cur)}_cur.push(a)});
   var _g=_groups[Math.min(Math.max((E||1)-1,0),_groups.length-1)]||_files;
   var _pref2=['hubcloud','gdflix','gdxfiles','gdtot','filepress','vcloud','fastdl','hubdrive','drive.google'];
   var _pick2=null;
   for(var _pj=0;_pj<_pref2.length;_pj++){_pick2=_g.filter(function(a){return (a.hostname||'').indexOf(_pref2[_pj])>=0&&!(window.__oaMir||{})[a.href]})[0];if(_pick2)break}
   if(!_pick2)_pick2=_g.filter(function(a){return !(window.__oaMir||{})[a.href]})[0];
   if(_pick2){(window.__oaMir||(window.__oaMir={}))[_pick2.href]=1;return _pick2}
  }
 }
 if(/savelinks\.me/i.test(location.hostname)){
  var _mir=[].slice.call(document.querySelectorAll('a[href^="http"]')).filter(function(a){return vis(a)&&!/savelinks\.me|t\.me/i.test(a.hostname||'')});
  var _pref=['gdxfiles','gdflix','multicloudlinks','filepress','hubcloud'];
  var _pick=null;
  for(var _pi=0;_pi<_pref.length;_pi++){_pick=_mir.filter(function(a){return (a.hostname||'').indexOf(_pref[_pi])>=0&&!(window.__oaMir||{})[a.href]})[0];if(_pick)break}
  if(!_pick)_pick=_mir.filter(function(a){return !(window.__oaMir||{})[a.href]&&/\/(file|video|view)\//i.test(a.getAttribute('href')||'')})[0];
  if(_pick){(window.__oaMir||(window.__oaMir={}))[_pick.href]=1;return _pick}
 }
 // "Watch Online" first (2026-12-05): on a file-host page the player
 // button beats any download button — the old order pressed "Download Now"
 // first. A Watch Online button means "play in the browser" on any site.
 // MLSBD (2026-12-05): the header nav has a "Watch Online" CATEGORY link
 // (/category/watch-online/) that comes before the title's real
 // "Watch Online in High Quality" links — pressing it opened the archive
 // and the helper looped onto a different title (Pathaan). Category/tag
 // links and post-nav links are never the video (same guard as the
 // "play" fallback pick below).
 // HubCloud file page (2026-12-15): its "Watch Online" link is an ad
 // (winexch) — never press it. The real path is "Generate Direct
 // Download Link" (then FSL/direct). Take that first on HubCloud.
 if(/hubcloud/i.test(location.hostname)){
  var _gd=cand(document).filter(function(e){return /generate\s+direct/i.test(tx(e))})[0];
  if(_gd)return _gd;
 }
 // gamerxyt (HubCloud direct-download page, 2026-12-15): the page embeds a
 // googleusercontent PREVIEW video (403 in the player) and a "Watch Online"
 // button — pressing Watch Online / sniffing the preview never reaches the
 // real file. The real file is behind FSL / Pixel / 10Gbps server buttons
 // (FSL direct verified live: range 206, seekable). Press those first, in
 // that order, before any Watch Online pick below.
 if(/gamerxyt/i.test(location.hostname)){
  var _srv=[/fsl/i,/pixel/i,/10\s*gbps/i,/direct\s*download/i];
  var _all=cand(document);
  for(var _si=0;_si<_srv.length;_si++){var _sb=_all.filter(function(e){return _srv[_si].test(tx(e))&&!/watch\s*online/i.test(tx(e))})[0];if(_sb)return _sb}
 }
 var _wo=cand(document).filter(function(e){return /watch\s*online/i.test(tx(e))&&!/winexch/i.test(e.getAttribute('href')||'')&&!/[/](?:tag|tags|category)[/]/i.test(e.getAttribute('href')||'')&&!isNav(e)})[0];
 if(_wo)return _wo;
 // moviekhhd-style: every episode is a row  [Server 1] [E1 Episode 01] [Server 2]; the label itself does nothing, the server button inside the row plays
 var mrows=[].slice.call(document.querySelectorAll('.btn-group')).filter(function(r){return r.querySelector('button[onclick*="kvid"],button[onclick*="vidsrc"]')});
 if(mrows.length){
  var mrow=null;
  if(E>0&&mrows.length>1){
   var mre=new RegExp('(?:^|[^a-z0-9])e0*'+E+'(?![0-9])','i');
   var mh=mrows.filter(function(r){var l=r.querySelector('.btn-ep');return l&&mre.test(tx(l))});
   if(S>0){var msr=new RegExp('(?:^|[^a-z0-9])s0*'+S+'(?![0-9])','i');var mh2=mh.filter(function(r){return msr.test(tx(r))});if(mh2.length)mh=mh2}
   mrow=mh[0]||null;
  }else if(E<=0||mrows.length===1){mrow=mrows[0]}
  if(mrow){
   var msb=[].slice.call(mrow.querySelectorAll('button')).filter(function(b){return /kvid|vidsrc/.test(b.getAttribute('onclick')||'')});
   if(msb.length){
    if(window.__oaRow!==mrow){window.__oaRow=mrow;window.__oaSvTried={}}
    (window.__oaSvTried||(window.__oaSvTried={}))['r:0']=1;
    return msb[0];
   }
  }
 }
 // nightflix-style watch page: the episode cards are plain divs (no link, no button) with the picture alt "Episode N"
 if(E>0&&/^[/]watch[/]/.test(location.pathname)){
  // several seasons: use the Previous / Next Season buttons until the wanted season shows, then wait for its episode list
  if(S>0){
   var nsb=[].slice.call(document.querySelectorAll('button')).filter(function(b){return vis(b)&&/^Season[ ]*[0-9]+/.test(tx(b))})[0];
   var nsc=nsb?+/^Season[ ]*([0-9]+)/.exec(tx(nsb))[1]:0;
   if(nsc&&nsc!==S){
    var nsn=document.querySelector('button[title="'+(S>nsc?'Next':'Previous')+' Season"]');
    if(nsn&&!nsn.disabled){if(Date.now()-(window.__oaSeAt||0)>900){window.__oaSeAt=Date.now();nsn.click()}return 'ask'}
   }
   if(Date.now()-(window.__oaSeAt||0)<1500)return 'ask';
  }
  var nre=new RegExp('^[ ]*(?:episode|ep)[ ]*0*'+E+'(?![0-9])','i');
  var ncd=[].slice.call(document.querySelectorAll('div[tabindex]')).filter(function(d){
   if(!vis(d)||d.querySelector('div[tabindex]'))return false;
   var im=d.querySelector('img[alt]');return !!im&&nre.test(im.getAttribute('alt')||'')});
  if(ncd.length){
   if(/now playing/i.test(tx(ncd[0]))){var npb=playBtn();return npb}
   return ncd[0];
  }
 }
 var scope=[document],cards=[].slice.call(document.querySelectorAll('[data-episode-number]'));
 if(E>0&&cards.length){
  var hit=cards.filter(function(c){var n=+c.getAttribute('data-episode-number'),sn=+c.getAttribute('data-season-number')||0;return n===E&&(!S||!sn||sn===S)});
  if(!hit.length)hit=cards.filter(function(c){var a=+c.getAttribute('data-range-start'),b=+c.getAttribute('data-range-end'),sn=+c.getAttribute('data-season-number')||0;return a&&b&&E>=a&&E<=b&&(!S||!sn||sn===S)});
  if(!hit.length)return 'ask';
  scope=hit;
 }
 if(E>0&&!cards.length){
  var HS='h1,h2,h3,h4,h5,h6,div,span,p,strong,b';
  var epOf=function(t){var m=/(?:episode|ep)\s*0*(\d+)(?:\s*[-\u2013]\s*0*(\d+))?/i.exec(t);return m?[+m[1],m[2]?+m[2]:+m[1]]:null};
  var isH=function(e){var t=tx(e);return t.length<60&&e.children.length<=2&&/^(?:s\d{1,2}\s*[\u2022|\-]?\s*)?(?:episode|ep)\s*0*\d+/i.test(t)&&!/download/i.test(t)};
  var heads=[].slice.call(document.querySelectorAll(HS)).filter(function(e){if(!isH(e))return false;var sm=/^s(\d{1,2})\b/i.exec(tx(e));if(S>0&&sm&&+sm[1]!==S)return false;var r=epOf(tx(e));return r&&E>=r[0]&&E<=r[1]});
  for(var hi=0;hi<heads.length;hi++){
   var c=heads[hi];
   for(var lv=0;lv<4&&c;lv++){
    c=c.parentElement;if(!c)break;
    if([].slice.call(c.querySelectorAll(HS)).filter(isH).length>1)break;
    var ds=cand(c).filter(function(e){return /download/i.test(tx(e))});
    if(!ds.length)continue;
    var qq=ds.map(function(e){return {e:e,q:qOf(e)}}).filter(function(o){return o.q});
    if(qq.length){var pe2=pickQ(qq);if(pe2){window.__oaPQ=qOf(pe2)}else if(X.length){try{OnairStep.noMoreQ()}catch(x){}}return pe2}
    return ds[0];
   }
  }
 }
 if(E>0&&!cards.length){
  var any=[].slice.call(document.querySelectorAll('a[href],button,[role=button]')).filter(function(e){return !e.disabled&&!bad.test(tx(e))&&!bad.test(e.getAttribute('href')||'')&&!e.getAttribute('data-oa-st')});
  var at=['data-num','data-number','data-episode','data-ep','data-episode-number'];
  var ep=null,i,j;
  for(i=0;i<any.length&&!ep;i++){for(j=0;j<at.length;j++){var v=any[i].getAttribute(at[j]);if(v===null||v==='')continue;var nm=String(v).match(/[0-9]+/g);if(nm&&+nm[nm.length-1]===E){ep=any[i];break}}}
  if(!ep){var hr=new RegExp('[/?&_=-](?:ep|episode)[-_=/]?0*'+E+'(?![0-9])','i');
   for(i=0;i<any.length;i++){var hh=any[i].getAttribute('href')||'';if(any[i].tagName==='A'&&!/^javascript/i.test(hh)&&hr.test(hh)&&!isNav(any[i])){ep=any[i];break}}}
  if(!ep){var rt=new RegExp('(?:^|[^a-z0-9])(?:s0*'+(S>0?S:'[0-9]+')+'[ ._-]*)?(?:e|ep|episode)[ ._-]*0*'+E+'(?![0-9])','i');
   for(i=0;i<any.length;i++){var t1=tx(any[i]);if(t1.length<100&&vis(any[i])&&rt.test(t1)&&!isNav(any[i])){ep=any[i];break}}}
  if(!ep){
   var isNum=function(x){var t=tx(x);return t.length>0&&t.length<=4&&!isNaN(+t)};
   var vv=any.filter(vis);
   for(i=0;i<vv.length&&!ep;i++){var e0=vv[i];if(!isNum(e0)||+tx(e0)!==E)continue;var p=e0.parentElement;for(var k=0;k<2&&p;k++){var n=[].slice.call(p.querySelectorAll('a,button,[role=button]')).filter(isNum).length;if(n>=5){ep=e0;break}p=p.parentElement}}
  }
  if(!ep){var rg=rangeEl();if(rg)return rg}
  if(ep&&!isCur(ep))return ep;
  if(ep){var pb0=playBtn();return pb0}
 }
 if(/kissasian|dramacool/i.test(location.hostname)&&/please wait|wait\s*\d+\s*(s|sec)|loading.*server/i.test((document.body&&document.body.innerText)||''))return 'ask';
 if(/javmost/i.test(location.hostname)){
  var _parts=cand(document).filter(function(e){return /select_part/.test(e.getAttribute('onclick')||'')&&/'child'/.test(e.getAttribute('onclick')||'')&&!e.getAttribute('data-oa-st')});
  if(_parts.length)return _parts[0];
  var _srv1=cand(document).filter(function(e){return /^\s*server\s*[0-9]{1,2}\s*$/i.test(tx(e))&&!e.getAttribute('data-oa-st')});
  if(_srv1.length)return _srv1[0];
 } /* JavMost: SERVER 1 + part 1 (select_part child, CryptoJS) is the only play path; generic play/server-group (>=2) never pressed it */
 if(/missav\./i.test(location.hostname)){
  /* Browser-proven 2026-12-18 SNOS-528: player duration loads after a few
     seconds, floating ad x closes, central Play opens one popunder but the
     video starts in the original tab. Old code play()ed before metadata and
     burned its clicks on the ad layer. Wait, close, then central play. */
  var _adRx=/tsyndicate|popads|popcash|exoclick|propeller|onclickads|adsterra|trafficjunky|juicyads|hilltopads/i;
  var _kill=function(){[].slice.call(document.querySelectorAll('a[href],iframe')).forEach(function(e){try{if(_adRx.test(e.getAttribute&&e.getAttribute('href')||'')||_adRx.test(e.src||'')){e.style.pointerEvents='none';e.remove()}}catch(x){}})};
  _kill();if(!window.__oaMissAd){window.__oaMissAd=1;try{new MutationObserver(_kill).observe(document.documentElement,{childList:true,subtree:true})}catch(x){}}
  [].slice.call(document.querySelectorAll('button,[role=button],a,span,div')).forEach(function(e){try{var t=tx(e);if(!/^(\u00d7|\u2715|\u2716|x|close)$/i.test(t)&&!/close/i.test(e.getAttribute('aria-label')||''))return;var r=e.getBoundingClientRect();if(r.width<10||r.width>64||r.height<10||r.height>64)return;if(e.closest&&e.closest('.plyr,#player,.player,video'))return;var st=getComputedStyle(e),par=e.parentElement,pst=par?getComputedStyle(par):st;if(st.position==='fixed'||st.position==='absolute'||pst.position==='fixed'||pst.position==='absolute')e.click()}catch(x){}});
  var _v=document.querySelector('video');
  if(!_v||!(_v.duration>0)||_v.readyState<1)return 'ask'; /* duration/metadata not loaded yet: do not press play, do not burn clicks */
  if(!_v.paused&&_v.currentTime>0)return 'ask'; /* already playing in original tab: stream sniff catches it */
  var _cp=document.querySelector('.plyr__control--overlaid,.plyr [aria-label="Play"],#player [aria-label="Play"],.vjs-big-play-button');
  if(_cp&&vis(_cp)&&!_cp.getAttribute('data-oa-st'))return _cp; /* central play: go() clicks it, popunder is killed natively, original page keeps playing */
  if(!_v.getAttribute('data-oa-st')){_v.setAttribute('data-oa-st','1');try{var _pp=_v.play();if(_pp&&_pp.catch)_pp.catch(function(){})}catch(x){}}
  return 'ask';
 } /* MissAV: wait duration -> close floating ad -> central play -> popunder killed, original tab plays */
 if(/javhd\./i.test(location.hostname)){
  [].slice.call(document.querySelectorAll('a,button,div,span')).forEach(function(e){if(/^\s*close\s*&\s*play\s*$/i.test(tx(e))&&e.children.length<=2){var p=e;for(var i=0;i<3&&p.parentElement;i++){p=p.parentElement;if(p.querySelector&&p.querySelector('video,iframe'))break}try{(p===e?e:p).style.pointerEvents='none';(p===e?e:p).remove()}catch(x){}}}); /* Close & Play = ad overlay over poster, never the player */
  var _sv=[].slice.call(document.querySelectorAll('button.button_choice_server')).filter(function(e){return vis(e)&&!e.getAttribute('data-oa-st')});
  if(_sv.length){var _rk=function(e){var t=tx(e);return /\btop\b/i.test(t)?0:/\bfast\b/i.test(t)?1:/\bhd\b/i.test(t)?2:/\bvip\b/i.test(t)?3:/\blive\b/i.test(t)?4:5};
   _sv.sort(function(a,b){return _rk(a)-_rk(b)});return _sv[0]}
 } /* JavHD: TOP/FAST/HD server first (Streamnow/Limecloud m3u8 live), all 12 in SERVER_JS failover */
 var pb=playBtn();if(pb)return pb;
 var qs=[];
 scope.forEach(function(r){cand(r).forEach(function(e){var q=qOf(e);if(q&&/download/i.test(tx(e)))qs.push({e:e,q:q})})});
 if(qs.length){var pe=pickQ(qs);if(pe){window.__oaPQ=qOf(pe)}else if(X.length){try{OnairStep.noMoreQ()}catch(x){}}return pe}
 var pri=[/fsl|fastest/i,/one[\s-]*click|direct(?![a-z])/i,/download\s*now|start\s*download|get\s*link|play\s*now|continue/i];
 var all=cand(document).filter(function(e){return /download|fsl|fast|direct(?![a-z])|click|continue|get link|play/i.test(tx(e))&&!/[/]cast[/]|[/]person[/]|[/]actor[/]/i.test(e.getAttribute('href')||'')});
 for(var i=0;i<pri.length;i++){var f=all.filter(function(e){return pri[i].test(tx(e))})[0];if(f)return f}
 var pl=cand(document).filter(function(e){return (/^(?:\u25B6\uFE0E?\s*)?(play|watch|watch now|watch online|stream|stream now|play movie|play episode|start watching)$/i.test(tx(e))||/watch\s*online/i.test(tx(e)))&&!/winexch/i.test(e.getAttribute('href')||'')&&!/[/](?:tag|tags|category)[/]/i.test(e.getAttribute('href')||'')})[0];
 if(pl)return pl;
 return null;
}
function fslLink(){
 try{
  // gamerxyt direct-download page: an FSL/Pixel/10Gbps anchor that already
  // points at an external file host is the real file — hand it straight to
  // the player instead of pressing through (saves the preview/403 detour).
  if(/gamerxyt|hubcloud/i.test(location.hostname)){
   var _ga=null,_gp=[/\bfsl\b/i,/\bpixel/i,/10\s*gbps/i];
   for(var _gi=0;_gi<_gp.length&&!_ga;_gi++)_ga=[].slice.call(document.querySelectorAll('a[href^="http"]')).filter(function(e){return vis(e)&&_gp[_gi].test(tx(e))&&e.hostname&&e.hostname!==location.hostname&&!/winexch|pixeldrain/i.test(e.href)})[0];
   if(_ga)return _ga.href;
  }
  var a=document.querySelector('a[data-host="fsl"][href^="http"]')||document.querySelector('a[href*="movielink.tv/d/"]');
  if(a&&a.href&&a.href.indexOf(location.host)<0)return a.href;
  var b=[].slice.call(document.querySelectorAll('a[data-host][href^="http"]')).filter(function(e){return /download now/i.test(e.textContent||'')&&e.href.indexOf(location.host)<0})[0];
  return b?b.href:'';
 }catch(x){return ''}
}
function go(n){
 if(human()){if(n<100)setTimeout(function(){go(n+1)},600);return}
 var fl=fslLink();
 if(fl){try{OnairStep.note('direct link on the page');OnairStep.direct(fl,(document.title||'').slice(0,100))}catch(x){}return}
 var el=find();
 if(el==='ask'){if(n<16)setTimeout(function(){go(n+1)},600);return}
 if(!el){if(n<16)setTimeout(function(){go(n+1)},600);else{try{OnairStep.note('no button found on this page')}catch(x){}try{var bl=[].slice.call(document.querySelectorAll('a[href],button,[role=button]')).filter(vis).map(function(e){return (tx(e)||'?').slice(0,16)+(e.disabled?'(off)':'')}).slice(0,7).join(' | ');OnairStep.note('buttons: '+bl)}catch(x){}try{var fl=[].slice.call(document.querySelectorAll('iframe')).map(function(f){return ((f.src||'').replace(/^https?:[/][/]/,'').split('/')[0])||'blank'}).slice(0,4).join(' | ');OnairStep.note('frames: '+(fl||'none'))}catch(x){}/* no player frame anywhere on this page: give up this website now */try{var _pf=false;[].slice.call(document.querySelectorAll('iframe,video')).forEach(function(e){var r=e.getBoundingClientRect();if(r.width>200&&r.height>120)_pf=true});if(!_pf){try{OnairStep.noPlayer()}catch(x){}}}catch(x){}}return}
 try{el.scrollIntoView({block:'center'})}catch(x){}
 if(el.tagName==='A')el.removeAttribute('target');
 if(el.__oaRg){el.setAttribute('data-oa-rg',String(+(el.getAttribute('data-oa-rg')||0)+1));try{OnairStep.clicked()}catch(x){}el.click();setTimeout(function(){go(0)},900);return}
 el.setAttribute('data-oa-st','1');
 try{OnairStep.picked(window.__oaPQ||0,location.href);window.__oaPQ=0;OnairStep.dlStep(/download|fsl|fastest|one[\s-]*click|direct(?![a-z])|get\s*link/i.test(tx(el)))}catch(x){}
 OnairStep.clicked();
 try{OnairStep.note('press: '+tx(el).slice(0,40))}catch(x){}
 setTimeout(function(){el.click()},400);
 if(!window.__oaLater){window.__oaLater=1;setTimeout(function(){var q=playBtn();if(q){q.setAttribute('data-oa-st','1');OnairStep.clicked();q.click()}},3000)}
}
go(0);
}catch(e){}
})(__S__,__E__,__Q__,__X__);
"""

// "Play Now": after going back to a page, lets the helper press its buttons there once more.
private val RESET_JS = """
(function(){try{
for(var k in window){if(k.indexOf('__ostep:')===0){try{delete window[k]}catch(e){window[k]=0}}}
[].slice.call(document.querySelectorAll('[data-oa-st]')).forEach(function(e){e.removeAttribute('data-oa-st')});
window.__oaLater=0;window.__oaPQ=0;
}catch(e){}})();
"""

// "Play Now" helper: when the first server of a page gives no good video, it presses the next server button (Server 1, Server 2 ...).
// __D__ = 0 only checks whether another server exists, 1 really presses it. Answers "1" (yes / pressed) or "0" (no other server).
private val SERVER_JS = """
(function(DO){
try{
var bad=/telegram|facebook|whatsapp|instagram|twitter|youtube|join|share|download|zip|advertis/i;
var SEL='button,[role=button],a,[onclick],div.server,div.server-item,[data-link-id],[data-server-name]';
function tx(e){return (e.innerText||e.textContent||'').replace(/\s+/g,' ').trim()}
function vis(e){var r=e.getBoundingClientRect();return r.width>20&&r.height>16}
function items(root,skip){return [].slice.call(root.querySelectorAll(SEL)).filter(function(e){var t=tx(e);return e!==skip&&vis(e)&&t.length>1&&t.length<=40&&!bad.test(t)&&!e.querySelector(SEL)})}
var byS=0;
// supjav: under "SERVER :" come FST / ST / VOE, then "DOWNLOAD :" with RG / SUBY (file hosts, not servers): those are left out
function noDl(l,head){
 var dh=[].slice.call(document.querySelectorAll('h1,h2,h3,h4,h5,h6,div,span,p,label,strong,b')).filter(function(e){return e.children.length<=3&&/^\s*download\s*:?\s*$/i.test(tx(e))&&(head.compareDocumentPosition(e)&4)});
 if(!dh.length)return l;
 return l.filter(function(e){return !dh.some(function(h){return !!(h.compareDocumentPosition(e)&4)})});
}
function group(){
 var st=items(document,null).filter(function(e){return /^\s*stream\s*[a-z0-9]{1,5}\s*$/i.test(tx(e))});
 if(st.length>=2&&st.length<=12){byS=1;return st}
 var heads=[].slice.call(document.querySelectorAll('h1,h2,h3,h4,h5,h6,div,span,p,label,strong,b')).filter(function(e){return e.children.length<=3&&/^\s*(select\s+|choose\s+)?(video\s+)?servers?\s*:?\s*$/i.test(tx(e))});
 for(var i=0;i<heads.length;i++){var p=heads[i];for(var k=0;k<4&&p;k++){p=p.parentElement;if(!p)break;var l=noDl(items(p,heads[i]),heads[i]);if(l.length>=2&&l.length<=12)return l}}
 var sd=[].slice.call(document.querySelectorAll('h1,h2,h3,h4,h5,h6,div,span,p,label,strong,b')).filter(function(e){return e.children.length<=3&&/^\s*(sub|dub|raw|softsub|hardsub)\s*:?\s*$/i.test(tx(e))});
 if(sd.length){var q=sd[0];for(var m=0;m<6&&q;m++){q=q.parentElement;if(!q)break;
  if(sd.every(function(h){return q.contains(h)})){var l3=items(q,null).filter(function(e){return sd.indexOf(e)<0});if(l3.length>=2&&l3.length<=16)return l3}}}
 var sn=items(document,null).filter(function(e){return /^\s*server\s*[0-9]{1,2}\s*$/i.test(tx(e))});
 if(sn.length>=2&&sn.length<=12)return sn;
 var cs=[].slice.call(document.querySelectorAll('[class*="server" i],[id*="server" i]'));
 for(var j=0;j<cs.length;j++){var l2=items(cs[j],null);if(l2.length>=2&&l2.length<=12)return l2}
 return null
}
function isAct(e){var c=' '+((e.className&&e.className.baseVal!==undefined)?e.className.baseVal:e.className)+' ';return / (active|selected|current|playing) /i.test(c)||e.getAttribute('aria-selected')==='true'||e.getAttribute('aria-pressed')==='true'||e.getAttribute('aria-current')==='true'||e.getAttribute('data-active')==='true'}
// moviekhhd-style row: the other server button of the same episode row (Server 1 -> Server 2)
var R=window.__oaRow;
if(R&&document.contains(R)){
 var rb=[].slice.call(R.querySelectorAll('button')).filter(function(b){return /kvid|vidsrc/.test(b.getAttribute('onclick')||'')});
 if(rb.length>=2){
  var TR=window.__oaSvTried||(window.__oaSvTried={});var rn=-1;
  for(var ri=0;ri<rb.length;ri++){if(!TR['r:'+ri]){rn=ri;break}}
  if(rn<0)return '0';
  if(!DO)return '1';
  TR['r:'+rn]=1;
  try{rb[rn].scrollIntoView({block:'center'})}catch(x){}
  try{OnairStep.clicked()}catch(x){}
  rb[rn].click();
  return '1';
 }
}
var _sels=[].slice.call(document.querySelectorAll('select')).filter(function(e){return vis(e)&&e.options&&e.options.length>=2});
for(var _si=0;_si<_sels.length;_si++){var _se=_sels[_si];var _opts=[].slice.call(_se.options);var _lab=((_se.getAttribute('aria-label')||'')+' '+(_se.name||'')+' '+(_se.id||'')+' '+(_se.className||''));
 var _near='';try{var _pp=_se.parentElement;for(var _k=0;_k<3&&_pp;_k++){_near+=' '+tx(_pp).slice(0,120);_pp=_pp.parentElement}}catch(x){}
 if(!/server/i.test(_lab)&&!_opts.some(function(o){return /server\s*[0-9]/i.test(o.text||'')})&&!/select\s+(video\s+)?server/i.test(_near))continue;
 var _T=window.__oaSelTried||(window.__oaSelTried={});var _key=location.href+'#sel'+_si;
 var _tried=_T[_key]||(_T[_key]={});_tried[_se.selectedIndex]=1;
 var _nx=-1;for(var _oi=0;_oi<_opts.length;_oi++){if(_opts[_oi].disabled)continue;if(/select|choose/i.test(_opts[_oi].text||'')&&!/server\s*[0-9]/i.test(_opts[_oi].text||''))continue;if(!_tried[_oi]){_nx=_oi;break}}
 if(_nx<0)continue;
 if(!DO)return '1';
 _tried[_nx]=1;
 try{_se.scrollIntoView({block:'center'})}catch(x){}
 try{OnairStep.clicked()}catch(x){}
 _se.selectedIndex=_nx;_se.value=_opts[_nx].value;
 try{_se.dispatchEvent(new Event('input',{bubbles:true}))}catch(x){}
 try{_se.dispatchEvent(new Event('change',{bubbles:true}))}catch(x){}
 try{_opts[_nx].click()}catch(x){}
 try{_se.click()}catch(x){}
 return '1';
}
var l=group();
if(/javhd\./i.test(location.hostname)){var _jb=[].slice.call(document.querySelectorAll('button.button_choice_server')).filter(vis);if(_jb.length>=2){var _jr=function(e){var t=tx(e);return /\btop\b/i.test(t)?0:/\bfast\b/i.test(t)?1:/\bhd\b/i.test(t)?2:/\bvip\b/i.test(t)?3:/\blive\b/i.test(t)?4:5};_jb.sort(function(a,b){return _jr(a)-_jr(b)});l=_jb}} /* JavHD failover: every server button, badge first */
if(!l&&/javmost/i.test(location.hostname)){l=items(document,null).filter(function(e){return /select_part/.test(e.getAttribute('onclick')||'')||/^\s*server\s*[0-9]{1,2}\s*$/i.test(tx(e))});if(!l.length)l=null} /* JavMost failover: next part/server button */
if(!l)return '0';
var T=window.__oaSvTried||(window.__oaSvTried={});
var seen={};for(var k0 in T)seen[k0]=1;
var SJ=/supjav/i.test(location.hostname);var RK={TV:0,EVS:1,VOE:2,VAS:3,LUC:4,FST:5,ST:9};function rk(e){var q=tx(e).toUpperCase();return RK[q]!==undefined?RK[q]:6}
var cur=l.filter(isAct);if(!cur.length&&!byS&&!SJ)cur=[l[0]];
function K(e){return tx(e)+'#'+l.indexOf(e)}
cur.forEach(function(e){seen[K(e)]=1;if(DO)T[K(e)]=1});
var nxl=l.filter(function(e){return !seen[K(e)]});if(SJ)nxl.sort(function(a,b){return rk(a)-rk(b)||l.indexOf(a)-l.indexOf(b)});var nx=nxl[0];
if(!nx)return '0';
if(!DO)return '1';
try{nx.scrollIntoView({block:'center'})}catch(x){}
if(nx.tagName==='A')nx.removeAttribute('target');
T[K(nx)]=1;
try{OnairStep.clicked()}catch(x){}
nx.click();
return '1';
}catch(e){return '0'}
})(__D__);
"""

// "Dub" choice of the Show section: finds the DUB servers of the episode page and presses the next one that was not tried yet.
// Answers "1" (a DUB server was pressed), "2" (a DUB server is already on) or "0" (no DUB server found / all tried).
private val AUDIO_JS = """
(function(){
try{
/* AnimeLok (animelok.cc): Hindi lives on the Multi-1/Multi-2 servers, not the default HD server.
   Press Multi (next untried one on a later ask), then the Hindi audio button. DOM .click() only:
   the page carries an invisible click-under overlay that hijacks real mouse/touch clicks.
   Answers like the generic dub step: "1" pressed, "2" already on Multi+Hindi, "0" none. */
if(/(^|\.)animelok\.cc$/i.test(location.hostname)){
 var atx=function(e){return (e.innerText||e.textContent||'').replace(/\s+/g,' ').trim()};
 var avis=function(e){var r=e.getBoundingClientRect();return r.width>16&&r.height>12};
 var aact=function(e){var c=' '+((e.className&&e.className.baseVal!==undefined)?e.className.baseVal:e.className)+' ';return / (active|selected|current|playing|watch-chip-active) /i.test(c)||e.getAttribute('aria-selected')==='true'||e.getAttribute('aria-pressed')==='true'};
 var btns=[].slice.call(document.querySelectorAll('button,[role=button],a')).filter(function(e){return avis(e)&&atx(e).length<=24});
 var multis=btns.filter(function(e){return /^multi[- ]?[12]$/i.test(atx(e))});
 var _pref=/^(English|Japanese)$/i.test('__LANG__')?'2':(/^(Malayalam)$/i.test('__LANG__')?'1':'');
 if(_pref)multis.sort(function(a,b){return (atx(a).slice(-1)===_pref?0:1)-(atx(b).slice(-1)===_pref?0:1)});
 if(!multis.length)return '0';
 var LANG='__LANG__';if(!/^(Hindi|Tamil|Telugu|Malayalam|English|Japanese|Kannada|Bengali)$/.test(LANG))LANG='Hindi';
 var hindi=btns.filter(function(e){return new RegExp('^'+LANG+'$','i').test(atx(e))&&!/languages/i.test(e.getAttribute('href')||'')})[0];
 var onMulti=multis.filter(aact)[0];
 if(onMulti&&hindi&&aact(hindi))return '2';
 /* already on a Multi server, only Hindi is missing: press it directly.
    (Consuming the Multi as "tried" here broke the next episode: the SPA
    keeps this state across episode changes, so ask 1 for ep2 skipped
    Multi-1 and pressed Multi-2 / gave up.) */
 if(onMulti&&hindi){try{OnairStep.clicked()}catch(x){}hindi.click();return '1'}
 var AT=window.__oaAlkT||(window.__oaAlkT={});
 var akey=location.pathname+'|'+document.title+'|';
 var target=null;
 if(onMulti&&hindi&&!AT[akey+atx(onMulti)])target=onMulti;
 else target=multis.filter(function(e){return e!==onMulti&&!AT[akey+atx(e)]})[0]||(!onMulti?multis.filter(function(e){return !AT[akey+atx(e)]})[0]:null)||null;
 if(!target)return '0';
 AT[akey+atx(target)]=1;
 try{OnairStep.clicked()}catch(x){}
 if(target!==onMulti)target.click();
 /* Hindi row appears after the Multi player loads: press it as soon as it shows (up to ~8 s) */
 var tries=0;
 if(window.__oaAlkIv)clearInterval(window.__oaAlkIv);
 var iv=window.__oaAlkIv=setInterval(function(){
  if(location.pathname+'|'+document.title+'|'!==akey){clearInterval(iv);return}
  tries++;
  var bs=[].slice.call(document.querySelectorAll('button,[role=button],a')).filter(function(e){return avis(e)&&new RegExp('^'+LANG+'$','i').test(atx(e))&&!/languages/i.test(e.getAttribute('href')||'')});
  if(bs.length){clearInterval(iv);if(!aact(bs[0])){try{OnairStep.clicked()}catch(x){}bs[0].click()}return}
  if(tries>16)clearInterval(iv);
 },500);
 return '1';
}
var bad=/telegram|facebook|whatsapp|instagram|twitter|youtube|join|share|download|zip|advertis/i;
var SEL='button,[role=button],a,[onclick],div.server,div.server-item,[data-link-id],[data-server-name],[data-hash]';
var H='h1,h2,h3,h4,h5,h6,div,span,p,label,strong,b';
function tx(e){return (e.innerText||e.textContent||'').replace(/\s+/g,' ').trim()}
function vis(e){var r=e.getBoundingClientRect();return r.width>20&&r.height>16}
function isAct(e){var c=' '+((e.className&&e.className.baseVal!==undefined)?e.className.baseVal:e.className)+' ';return / (active|selected|current|playing) /i.test(c)||e.getAttribute('aria-selected')==='true'||e.getAttribute('aria-pressed')==='true'||e.getAttribute('aria-current')==='true'||e.getAttribute('data-active')==='true'}
var WANT='__LANG__'==='sub'?'sub':'dub';var d=[].slice.call(document.querySelectorAll('[data-type="'+WANT+'" i] .server,[data-type="'+WANT+'" i] [data-link-id],[data-type="'+WANT+'" i] [data-server-name],.servers-'+WANT+' .server-item,.servers-'+WANT+' .item'));
d=d.concat([].slice.call(document.querySelectorAll('[data-type="'+WANT+'" i],[data-lang="'+WANT+'" i],[data-audio="'+WANT+'" i],[data-category="'+WANT+'" i]')).filter(function(e){return !e.querySelector('.server,[data-link-id],[data-server-name],.server-item')}));
d=d.filter(function(e,i){var t=e.getAttribute('data-server-name')||tx(e);return d.indexOf(e)===i&&t.length>0&&t.length<=40&&!bad.test(t)});
if(!d.length){
 var all=[].slice.call(document.querySelectorAll(H)).filter(function(e){return e.children.length<=3});
 var hd=all.filter(function(e){return (WANT==='sub'?/^\s*(sub|raw|softsub|hardsub|subbed)\s*:?\s*$/i:/^\s*(dub|dubbed|english\s*dub)\s*:?\s*$/i).test(tx(e))});
 var ot=all.filter(function(e){return (WANT==='sub'?/^\s*(dub|dubbed|english\s*dub)\s*:?\s*$/i:/^\s*(sub|raw|softsub|hardsub|subbed)\s*:?\s*$/i).test(tx(e))});
 for(var i=0;i<hd.length&&!d.length;i++){
  var h=hd[i],p=h;
  for(var k=0;k<5&&p&&!d.length;k++){
   p=p.parentElement;if(!p)break;
   var l=[].slice.call(p.querySelectorAll(SEL)).filter(function(e){var t=tx(e);return e!==h&&!h.contains(e)&&vis(e)&&t.length>1&&t.length<=40&&!bad.test(t)&&!e.querySelector(SEL)&&(h.compareDocumentPosition(e)&4)&&!ot.some(function(o){return (h.compareDocumentPosition(o)&4)&&(o.compareDocumentPosition(e)&4)})});
   if(l.length)d=l;
  }
 }
}
if(!d.length)return '0';
var T=window.__oaDubT||(window.__oaDubT={});
function K(e){return WANT+'|'+location.href+'|'+(e.getAttribute('data-hash')||'')+'|'+tx(e)+'#'+d.indexOf(e)}
var first=true;for(var q in T){first=false;break}
/* both SUB and DUB rows mark a server active; always click wanted row */
var nx=d.filter(function(e){return !T[K(e)]})[0];
if(!nx)return '0';
T[K(nx)]=1;
var c=(nx.tagName==='A'||nx.tagName==='BUTTON')?nx:(nx.querySelector('a,button')||nx);
if(c.tagName==='A')c.removeAttribute('target');
try{c.scrollIntoView({block:'center'})}catch(x){}
try{OnairStep.clicked()}catch(x){}
c.click();
return '1';
}catch(e){return '0'}
})()
"""

// "Play Now" helper for every frame of the hidden page: starts the video (muted) and presses the big round play button of the player,
// so the real video address shows up. It only works while Play Now is active (OnairStep.armed()).
private val AUTO_JS = """
(function(){
try{
if(window.__onairAuto)return;window.__onairAuto=1;
var n=0;
var BTN='.vjs-big-play-button,.jw-icon-display,.jw-display-icon-container,.plyr__control--overlay,.fp-play,.ytp-large-play-button,.play-button,.btn-play,.bigplay,.big-play,.big-play-button,.play-icon,.play_button,.playbtn,.video-play,.jwplay,[aria-label="Play"],[aria-label="play"],[title="Play"]';
function armed(){try{return !!(window.OnairStep&&OnairStep.armed&&OnairStep.armed())}catch(e){return false}}
function vis(e){try{var r=e.getBoundingClientRect();return r.width>12&&r.height>12}catch(x){return false}}
function tick(){
 if(++n>150){clearInterval(t);return}
 if(!armed())return;
 if(/missav\./i.test(location.hostname)){
  /* Browser-proven sequence: wait duration/metadata, close floating ad x,
     press central play once per 2.5s (popunder killed natively, original
     tab starts). Generic tick play()ed every 700ms before metadata and
     burned its 2 button clicks on the ad layer. */
  try{
   var _adRx2=/tsyndicate|popads|popcash|exoclick|propeller|onclickads|adsterra|trafficjunky|juicyads|hilltopads/i;
   [].slice.call(document.querySelectorAll('a[href],iframe')).forEach(function(e){try{if(_adRx2.test(e.getAttribute&&e.getAttribute('href')||'')||_adRx2.test(e.src||''))e.remove()}catch(x){}});
   [].slice.call(document.querySelectorAll('button,[role=button],a,span,div')).forEach(function(e){try{var t=(e.innerText||e.textContent||'').replace(/\s+/g,' ').trim();if(!/^(\u00d7|\u2715|\u2716|x|close)$/i.test(t)&&!/close/i.test(e.getAttribute('aria-label')||''))return;var r=e.getBoundingClientRect();if(r.width<10||r.width>64||r.height<10||r.height>64)return;if(e.closest&&e.closest('.plyr,#player,.player,video'))return;var st=getComputedStyle(e),par=e.parentElement,pst=par?getComputedStyle(par):st;if(st.position==='fixed'||st.position==='absolute'||pst.position==='fixed'||pst.position==='absolute')e.click()}catch(x){}});
   var _mv=document.querySelector('video');
   if(!_mv||!(_mv.duration>0)||_mv.readyState<1)return; /* wait for duration/metadata load */
   if(!_mv.paused&&_mv.currentTime>0)return; /* playing in original tab */
   if(Date.now()-(window.__oaMissAt||0)<2500)return;
   window.__oaMissAt=Date.now();_mv.muted=true;
   var _cp2=document.querySelector('.plyr__control--overlaid,.plyr [aria-label="Play"],#player [aria-label="Play"],.vjs-big-play-button');
   if(_cp2&&vis(_cp2))_cp2.click();else{var _mp=_mv.play();if(_mp&&_mp.catch)_mp.catch(function(){})}
  }catch(x){}
  return;
 }
 var playing=false;
 try{var vs=document.getElementsByTagName('video');
  for(var i=0;i<vs.length;i++){var v=vs[i];
   if(!v.paused&&!v.ended&&v.currentTime>0){playing=true;continue}
   if(v.paused&&!v.ended){v.muted=true;var p=v.play();if(p&&p.catch)p.catch(function(){})}}}catch(e){}
 if(playing)return;
 // animesuge: the player starts only after the text button "Watch" is pressed
 if(/animesuge|aniwatch|anix/i.test(location.hostname)){try{
  var WR=/^(watch|watch now|play)$/i;
  var wb=[].slice.call(document.querySelectorAll('button,a,div,span')).filter(function(e){
   return WR.test((e.innerText||'').trim())&&vis(e)&&![].some.call(e.children,function(ch){return WR.test((ch.innerText||'').trim())})});
  for(var w=0;w<wb.length;w++){var wc=+(wb[w].getAttribute('data-oa')||0);
   if(wc>=2)continue;wb[w].setAttribute('data-oa',String(wc+1));wb[w].click();return}
 }catch(e){}}
 try{var bs=document.querySelectorAll(BTN);
  for(var j=0;j<bs.length;j++){var b=bs[j];var c=+(b.getAttribute('data-oa')||0);
   if(c>=2||!vis(b))continue;
   b.setAttribute('data-oa',String(c+1));b.click();return}}catch(e){}
 // no known play button: press the middle of the biggest player box (custom players, e.g. moviekhhd)
 try{var pc=document.querySelectorAll('video,[class*=player],[id*=player],[class*=Player]'),bb=null,ba=0;
  for(var k=0;k<pc.length;k++){var r=pc[k].getBoundingClientRect(),a=r.width*r.height;
   if(r.width>150&&r.height>100&&a>ba&&+(pc[k].getAttribute('data-oa2')||0)<3){ba=a;bb=pc[k]}}
  if(bb){var q=+(bb.getAttribute('data-oa2')||0);bb.setAttribute('data-oa2',String(q+1));
   var rr=bb.getBoundingClientRect(),el=document.elementFromPoint(rr.left+rr.width/2,rr.top+rr.height/2)||bb;
   el.click()}}catch(e){}
}
var t=setInterval(tick,700);
}catch(e){}
})();
"""

// "Play Now": spots a human check (Cloudflare "Verifying you are human", captcha) on the hidden page.
// It never solves anything. A check that stays about 4 s is reported, so the app can show the page to the person.
private val HUMAN_JS = """
(function(){
try{
if(window!==window.top||window.__onairHum)return;
window.__onairHum=1;
var n=0,hit=0,sent=null;
function seen(){
 try{
  var t=document.title||'',b=(document.body&&document.body.innerText)||'';
  if(/^(just a moment|attention required|security check|checking your browser)/i.test(t))return true;
  if(b.length<1200&&/verifying you are human|verify you are human|checking if the site connection is secure|performing security verification|press (&|and) hold|are you a robot/i.test(b))return true;
  var fr=document.querySelectorAll('iframe[src*="challenges.cloudflare.com"],iframe[src*="hcaptcha.com"],iframe[src*="recaptcha"]');
  for(var i=0;i<fr.length;i++){var r=fr[i].getBoundingClientRect(),cs=getComputedStyle(fr[i]);
   if(r.width>100&&r.height>40&&cs.visibility!=='hidden'&&cs.display!=='none')return true}
 }catch(e){}
 return false;
}
function tick(){
 if(++n>1500){clearInterval(t);return}
 hit=seen()?hit+1:0;
 var want=hit>=5;
 if(want!==sent){sent=want;try{OnairStep.human(want)}catch(e){}}
}
var t=setInterval(tick,800);
}catch(e){}
})();
"""

private val SNIFF_JS = """
(function(){
if(window.__onairSniff)return;
window.__onairSniff=1;
var seen={};
var SUBX=/\.(vtt|srt|ass|ssa|ttml|dfxp)(\?|#|$)/i;
var SUBU=/\.(vtt|srt|ass|ssa|ttml|dfxp)(\?|#|$)|subtitle|caption|[?&]format=(srt|vtt)/i;
var subSeen={},subN=0;
function subRep(u,label,lang){
  try{
    u=new URL(u,location.href).href;
    if(!/^https?:/i.test(u))return;
    u=u.split('#')[0];
    if(subSeen[u]||subN>=48)return;
    if(/thumb|storyboard|sprite|preview|seek/i.test(u.split(/[?#]/)[0].split('/').pop()||''))return;
    if(!label&&!lang){var _fm=/(?:^|[-_.])(eng|ben|hin|jpn|spa|fre|fra|ger|deu|ita|por|rus|ara|tur|kor|chi|zho|dut|nld|swe|dan|fin|nob|nor|ind|vie|tha|pol|ukr)(?:[-_.]\d+)?\.(?:vtt|srt|ass|ssa|ttml|dfxp)$/i.exec(u.split(/[?#]/)[0].split('/').pop()||'');if(_fm)lang=_fm[1].toLowerCase()}
    subSeen[u]=1;subN++;
    var B=window.OnairBr;
    if(B&&B.sub)B.sub(u,String(label||'').slice(0,60),String(lang||'').slice(0,12),location.href);
  }catch(e){}
}
function subWalk(o,d){
  try{
    if(!o||d>5)return;
    if(Array.isArray(o)){for(var i=0;i<o.length&&i<80;i++)subWalk(o[i],d+1);return}
    if(typeof o!=='object')return;
    var u=o.file||o.src||o.url||o.link||o.path||'';
    if(typeof u==='string'&&u&&(SUBU.test(u)||/captions|subtitles/i.test(String(o.kind||o.type||''))))subRep(u,o.label||o.name||o.title||o.language||o.lang||'',o.srclang||o.lang||o.code||o.language||'');
    for(var k in o){if(o[k]&&typeof o[k]==='object')subWalk(o[k],d+1)}
  }catch(e){}
}
function subJson(t){
  try{
    if(!t||t.length>400000||!/\.(vtt|srt|ass|ssa)|subtitle|caption/i.test(t))return;
    subWalk(JSON.parse(t),0);
  }catch(e){}
}
function subScan(){
  try{
    var l=document.querySelectorAll('track[src]');
    for(var i=0;i<l.length;i++){var kd=String(l[i].kind||'subtitles').toLowerCase();if(kd==='subtitles'||kd==='captions')subRep(l[i].src,l[i].label||'',l[i].srclang||'')}
  }catch(e){}
  try{
    var jw=window.jwplayer;
    if(jw){var p=jw(),it=p&&p.getPlaylistItem&&p.getPlaylistItem(),tk=it&&it.tracks;
      if(tk)for(var j=0;j<tk.length;j++){var q=tk[j];if(q&&q.file&&(!q.kind||/captions|subtitles/i.test(q.kind)))subRep(q.file,q.label||'',q.language||'')}}
  }catch(e){}
  try{
    var vj=window.videojs;
    if(vj&&vj.getPlayers){var ps=vj.getPlayers();for(var n in ps){var pl=ps[n];if(!pl||!pl.remoteTextTracks)continue;var rt=pl.remoteTextTracks();for(var m=0;m<rt.length;m++){var x=rt[m];if(x&&x.src)subRep(x.src,x.label||'',x.language||'')}}}
  }catch(e){}
}
try{setInterval(subScan,1000)}catch(e){}
var subHtmlN=0;
function subHtml(){try{if(++subHtmlN>20)return;var h=document.documentElement?document.documentElement.innerHTML:'';if(!h||h.length>900000||!/captions|subtitles/i.test(h))return;h=h.replace(/\\\//g,'/');var re=/"(?:file|src|url)"\s*:\s*"([^"]+\.(?:vtt|srt|ass|ssa)(?:\?[^"]*)?)"([^}]{0,200})/gi,m;while((m=re.exec(h))){var lb=/"label"\s*:\s*"([^"]+)"/i.exec(m[2])||/"label"\s*:\s*"([^"]+)"/i.exec(h.slice(Math.max(0,m.index-200),m.index));if(/captions|subtitles/i.test(m[2])||lb)subRep(m[1],lb?lb[1]:'','')}}catch(e){}}
try{setInterval(subHtml,2000)}catch(e){}
try{setInterval(function(){try{var es=performance.getEntriesByType('resource');for(var i=0;i<es.length;i++){if(SUBX.test(String(es[i].name).split('#')[0]))subRep(es[i].name,'','')}}catch(e){}},2000)}catch(e){}
var EXT=/\.(m3u8|mp4|m4v|mkv|webm|mov|flv|3gp|mpd)(\?|#|\/|$)/i;
var SEG=/\.(m4s|ts|aac|m4a|cmfv|cmfa|vtt|srt|jpg|jpeg|png|gif|webp|svg|css|js|json|woff2?|ico)(\?|#|$)/i;
function abs(u){try{return new URL(u,location.href).href}catch(e){return ''}}
function rep(u,k){
  try{
    u=abs(u);
    if(!u||!/^https?:/i.test(u))return;
    u=u.split('#')[0];
    if(seen[u]===k)return;
    seen[u]=k;
    var B=window.OnairBr;
    if(B)B.found(u,k||'',location.href,document.title||'');
  }catch(e){}
}
function isHls(u,ct,t){
  return /mpegurl/i.test(ct||'')||/\.m3u8(\?|#|$)/i.test(u)||(/^\s*#EXTM3U/.test(t||'')&&/#EXT-X-/.test(t||''));
}
function kindOf(u,ct,t){
  if(isHls(u,ct,t))return /#EXT-X-STREAM-INF/.test(t||'')?'m3u8m':'m3u8';
  var m=EXT.exec(u);
  return m?m[1].toLowerCase():'';
}
function res(u,list){
  try{
    var B=window.OnairBr;
    if(B&&B.res&&list)B.res(u.split('#')[0],list);
  }catch(e){}
}
function inspect(u,ct,t,len){
  u=abs(u);
  if(!u||SEG.test(u.split('#')[0]))return;
  var k=kindOf(u,ct,t);
  if(!k&&/dash\+xml/i.test(ct||''))k='mpd';
  if(!k&&len>=3000000&&/^video\//i.test(ct||'')&&!/mp2t|iso\.segment/i.test(ct||''))k='video';
  if(k){
    rep(u,k);
    if(k==='m3u8m'){
      var m=(t||'').match(/RESOLUTION=\d+x\d+/gi);
      if(m)res(u,m.join(',').replace(/RESOLUTION=/gi,''));
    }
  }
}
try{
  var xo=XMLHttpRequest.prototype.open,xs=XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open=function(m,u){try{this.__ou=u;if(SUBU.test(String(u).split('#')[0])&&!/\.json(\?|#|$)/i.test(String(u)))subRep(u,'','')}catch(e){}return xo.apply(this,arguments)};
  XMLHttpRequest.prototype.send=function(){
    var x=this;
    try{x.addEventListener('load',function(){
      try{
        var au=abs(x.__ou),ct=x.getResponseHeader('content-type')||'',t='';
        if(x.responseType==='json'&&x.response)subWalk(x.response,0);else if(x.responseType===''||x.responseType==='text')subJson(x.responseText);
        if(!au||SEG.test(au.split('#')[0]))return;
        var hl=/mpegurl/i.test(ct)||/\.m3u8(\?|#|$)/i.test(au);
        var amb=!ct||/text\/plain|octet-stream|binary/i.test(ct);
        if(hl||amb){
          var rt=x.responseType;
          if(rt===''||rt==='text')t=(x.responseText||'').slice(0,6000);
          else if(rt==='arraybuffer'&&x.response&&x.response.byteLength<3000000)t=new TextDecoder().decode(new Uint8Array(x.response,0,Math.min(6000,x.response.byteLength)));
        }
        inspect(au,ct,t,+x.getResponseHeader('content-length')||0);
      }catch(e){}
    })}catch(e){}
    return xs.apply(this,arguments);
  };
}catch(e){}
try{
  if(window.fetch){
    var of=window.fetch;
    window.fetch=function(a,b){
      var p=of.apply(this,arguments);
      try{
        var u=abs(typeof a==='string'?a:((a&&a.url)||String(a)));
        if(SUBU.test(u.split('#')[0])&&!/\.json(\?|#|$)/i.test(u))subRep(u,'','');
        p.then(function(r){
          try{
            var _ct=r.headers.get('content-type')||'';if((/json|text/i.test(_ct)||/getSources|megaplay|\/sources/i.test(u))&&(+r.headers.get('content-length')||0)<400000)r.clone().text().then(subJson,function(){});
            if(!u||SEG.test(u.split('#')[0]))return;
            var ct=r.headers.get('content-type')||'',len=+r.headers.get('content-length')||0;
            var hl=/mpegurl/i.test(ct)||/\.m3u8(\?|#|$)/i.test(u);
            var amb=!ct||/text\/plain|octet-stream|binary/i.test(ct);
            if(hl||(amb&&len<2000000)){
              r.clone().text().then(function(t){inspect(u,ct,t.slice(0,6000))},function(){});
            }else inspect(u,ct,'',len);
          }catch(e){}
        },function(){});
      }catch(e){}
      return p;
    };
  }
}catch(e){}
function vid(el){
  try{
    var s=el.currentSrc||el.src;
    if(!s||/^(blob|data|about|javascript):/i.test(s))return;
    var a=abs(s);
    rep(a,kindOf(a,'','')||'video');
    if(el.videoWidth>0&&el.videoHeight>0)res(a,el.videoWidth+'x'+el.videoHeight);
  }catch(e){}
}
try{
  ['loadstart','loadedmetadata','play','playing'].forEach(function(n){
    document.addEventListener(n,function(e){var t=e.target;if(t&&t.tagName==='VIDEO')vid(t)},true);
  });
}catch(e){}
try{
  setInterval(function(){var l=document.getElementsByTagName('video');for(var i=0;i<l.length;i++)vid(l[i])},2500);
}catch(e){}
function doc(){
  try{
    var ct=document.contentType||'';
    if(ct==='text/html'||ct==='application/xhtml+xml')return;
    if(/^video\//i.test(ct)&&!/mp2t/i.test(ct)){rep(location.href,kindOf(location.href,'','')||'video');return}
    var t=document.body?(document.body.innerText||'').slice(0,6000):'';
    inspect(location.href,ct,t);
  }catch(e){}
}
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',doc);else doc();
})();
"""

// Resolution numbers such as 1920x1080 (from HLS playlists or from the page's own <video>)
private val DIM_RE = Regex("(\\d{2,5})x(\\d{2,5})", RegexOption.IGNORE_CASE)
private val RES_RE = Regex("RESOLUTION=(\\d{2,5})x(\\d{2,5})", RegexOption.IGNORE_CASE)

private const val I_CLOSE = 0
private const val I_RELOAD = 1
private const val I_BACK = 2
private const val I_FWD = 3
private const val I_HOME = 4
private const val I_MORE = 5
private const val I_PLAY = 6
private const val I_LOCK = 7
private const val I_SEARCH = 8
private const val I_COPY = 9
private const val I_CHECK = 10
private const val I_NEWTAB = 11
private const val I_STAR = 12
private const val I_FIND = 13
private const val I_SHARE = 14
private const val I_SHIELD = 15
private const val I_MOON = 16
private const val I_DESKTOP = 17
private const val I_LINK = 18
private const val I_TRASH = 19
private const val I_TABS = 20
private const val I_HIST = 21
private const val I_DOWNLOAD = 22
private const val I_STORAGE = 23
private const val I_UNDER = 24
private const val I_TRANSLATE = 25

private const val SM_VIDEOS = 0
private const val SM_MENU = 1
private const val SM_BOOKMARKS = 2
private const val SM_HISTORY = 3
private const val SM_TABS = 4
private const val SM_DOWNLOADS = 5

// The start page is served from inside the app (no network needed) under this made-up address.
private const val START_HOST = "onair.start"
private const val START_URL = "https://onair.start/"
private const val SEARCH_HOST = "onair.search"
private const val UC_PROFILE = "onair_undercover"
private const val DESKTOP_JS = "(function(){try{if(navigator.userAgent.indexOf('X11; Linux x86_64')<0)return;" +
    "function fix(){var m=document.querySelector('meta[name=viewport]');" +
    "if(!m){m=document.createElement('meta');m.name='viewport';(document.head||document.documentElement).appendChild(m);}" +
    "if(m.content!=='width=1024')m.content='width=1024';}" +
    "fix();new MutationObserver(fix).observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:['content']});}catch(e){}})();"
private const val DESKTOP_UA =
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

// Translate whole page to English (Ruposh 2026-12-31): every visible
// text node, page/video titles, placeholders, alt/title/aria labels.
// Native side does the network call (no CSP block, no key in app);
// this script collects, applies, watches new content, and restores.
private const val TRANSLATE_JS = """(function(){try{
if(window.__onairTr){var T0=window.__onairTr;T0.on=true;T0.watch();T0.scan();return;}
var T={on:true,cjk:false,cache:{},pending:{},asked:{},tries:{},seq:0,orig:new WeakMap(),attrs:[],title0:document.title,timer:0,obs:null};
window.__onairTr=T;
function skipEl(e){if(!e)return true;if(e.id==='__onairTrPill')return true;return /^(SCRIPT|STYLE|NOSCRIPT|CODE|PRE|TEXTAREA|INPUT|SELECT|SVG|CANVAS|IFRAME|VIDEO|AUDIO|TRACK)$/.test(e.tagName)||e.isContentEditable;}
function pill(show){try{var d=document.getElementById('__onairTrPill');if(show&&!d){d=document.createElement('div');d.id='__onairTrPill';d.textContent='Translating\u2026';d.style.cssText='position:fixed;left:50%;bottom:18px;transform:translateX(-50%);z-index:2147483647;background:rgba(20,20,24,.85);color:#fff;font:600 13px/1.4 sans-serif;padding:8px 16px;border-radius:999px;pointer-events:none;border:1px solid rgba(255,255,255,.35)';(document.body||document.documentElement).appendChild(d);}else if(!show&&d)d.remove();}catch(e){}}
function wanted(t){t=(t||'').trim();if(!t||t.length>2000)return false;if(t.length<2&&!/[\u3040-\u30FF\u3400-\u9FFF\uAC00-\uD7AF]/.test(t))return false;if(!/[A-Za-z\u00C0-\u024F\u0370-\u1FFF\u3040-\u30FF\u3400-\u9FFF\uAC00-\uD7AF\u0400-\u04FF\u0600-\u06FF\u0900-\u097F]/.test(t))return false;if(/^(https?:\/\/|www\.)/i.test(t))return false;if(/^[A-Z]{2,8}[-_ ]?\d{2,5}$/.test(t))return false;return true;}
function nonLatin(t){return /[^\x00-\x7F]/.test(t);}
function applyText(n){var o=T.orig.get(n);if(o==null)return;var k=o.trim();var v=T.cache[k];if(v&&n.nodeValue!==o.replace(k,v))n.nodeValue=o.replace(k,v);}
function applyAttr(a){var v=T.cache[a[2].trim()];if(v&&a[0].getAttribute(a[1])!==v)a[0].setAttribute(a[1],v);}
function applyAll(){if(!T.on)return;var tw=document.createTreeWalker(document.body||document.documentElement,NodeFilter.SHOW_TEXT);var n;while(n=tw.nextNode())applyText(n);T.attrs.forEach(applyAttr);var tv=T.cache[(T.title0||'').trim()];if(tv&&document.title!==tv)document.title=tv;}
window.__onairTrDone=function(id,json){try{var arr=JSON.parse(json);var src=T.pending[id]||[];delete T.pending[id];var failed=false;for(var i=0;i<src.length;i++){delete T.asked[src[i]];if(arr[i])T.cache[src[i]]=arr[i];else failed=true;}applyAll();if(!Object.keys(T.pending).length)pill(false);if(failed&&T.on){setTimeout(function(){for(var q=0;q<src.length;q++)if(!T.cache[src[q]])T.tries[src[q]]=0;T.scan();},20000);}}catch(e){pill(false);}};
T.scan=function(){if(!T.on)return;var need={},list=[],prio={};
if(document.title&&document.title!==T.title0&&T.cache[(T.title0||'').trim()]!==document.title)T.title0=document.title;
function ask(t,top){t=(t||'').trim();if(/[\u3040-\u30FF\u3400-\u9FFF\uAC00-\uD7AF]/.test(t))T.cjk=true;if(wanted(t)&&!T.cache[t]&&!T.asked[t]&&(T.tries[t]||0)<4){if(!need[t]){need[t]=1;list.push(t);prio[t]=(top==null?1e9:top);}else if(top!=null&&top<prio[t])prio[t]=top;}}
ask(T.title0,-1);
var root=document.body||document.documentElement;if(!root)return;
var tw=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);var n;
while(n=tw.nextNode()){if(skipEl(n.parentElement)||(n.parentElement&&n.parentElement.closest&&n.parentElement.closest('script,style,pre,code,textarea,svg,iframe,video,audio,[contenteditable]')))continue;var cur=n.nodeValue;if(!T.orig.has(n))T.orig.set(n,cur);else{var o0=T.orig.get(n);var tr0=T.cache[(o0||'').trim()];if(cur!==o0&&(!tr0||cur!==o0.replace((o0||'').trim(),tr0)))T.orig.set(n,cur);}var tp=1e9;var ok0=(T.orig.get(n)||'').trim();if(wanted(ok0)&&!T.cache[ok0]&&!T.asked[ok0]){try{var r=n.parentElement.getBoundingClientRect();tp=(!r.width&&!r.height)?2e6:((r.bottom<0||r.top>innerHeight)?1e6+Math.abs(r.top):r.top);}catch(e){}}ask(T.orig.get(n),tp);}
var els=root.querySelectorAll('[placeholder],[title],[alt],[aria-label]');
for(var i=0;i<els.length;i++){var e=els[i];if(/^(SCRIPT|STYLE|SVG|CANVAS|IFRAME|VIDEO|AUDIO)$/.test(e.tagName))continue;['placeholder','title','alt','aria-label'].forEach(function(at){var v=e.getAttribute(at);if(!v||!wanted(v))return;var rec=null;for(var j=0;j<T.attrs.length;j++)if(T.attrs[j][0]===e&&T.attrs[j][1]===at){rec=T.attrs[j];break;}if(!rec){rec=[e,at,v];T.attrs.push(rec);}else{var trv=T.cache[rec[2].trim()];if(v!==rec[2]&&v!==trv)rec[2]=v;}ask(rec[2],-0.5);});}
applyAll();
list.sort(function(a,b){return ((nonLatin(b)?1:0)-(nonLatin(a)?1:0))||((prio[a]||0)-(prio[b]||0))||(a.length-b.length);});list=list.slice(0,400);if(list.length)pill(true);
var chunk=[],chars=0;
function send(){if(!chunk.length)return;var id=++T.seq;T.pending[id]=chunk;for(var i=0;i<chunk.length;i++){T.asked[chunk[i]]=1;T.tries[chunk[i]]=(T.tries[chunk[i]]||0)+1;}try{OnairBr.translate(JSON.stringify(chunk),id);}catch(e){for(var j=0;j<chunk.length;j++)delete T.asked[chunk[j]];delete T.pending[id];if(!Object.keys(T.pending).length)pill(false);}chunk=[];chars=0;}
for(var c=0;c<list.length;c++){var t=list[c];if(chunk.length>=30||(chars+t.length>6000&&chunk.length))send();chunk.push(t);chars+=t.length;}
send();
};
T.off=function(){T.on=false;pill(false);if(T.obs)T.obs.disconnect();var tw=document.createTreeWalker(document.body||document.documentElement,NodeFilter.SHOW_TEXT);var n;while(n=tw.nextNode()){var o=T.orig.get(n);if(o!=null)n.nodeValue=o;}T.attrs.forEach(function(a){a[0].setAttribute(a[1],a[2]);});document.title=T.title0;};
T.watch=function(){if(T.obs)T.obs.disconnect();T.obs=new MutationObserver(function(){if(!T.on)return;clearTimeout(T.timer);T.timer=setTimeout(function(){T.scan();},900);});if(document.body)T.obs.observe(document.body,{childList:true,subtree:true,characterData:true});};
T.watch();T.scan();setTimeout(function(){T.scan();},2000);setTimeout(function(){T.scan();},6000);T.iv=setInterval(function(){if(!T.on){clearInterval(T.iv);return;}if(!Object.keys(T.pending).length){var before=Object.keys(T.cache).length;T.scan();if(!Object.keys(T.pending).length&&Object.keys(T.cache).length===before){T.idle=(T.idle||0)+1;if(T.idle>=2)clearInterval(T.iv);}else T.idle=0;}},7000);
}catch(e){}})();"""
private const val TRANSLATE_OFF_JS = "(function(){try{if(window.__onairTr)window.__onairTr.off();}catch(e){}})();"

// Small line icons for the start page (same style as the app's own icons)
// Onair Smart Search logo (small transparent PNG, shown above the smart search bar)
private const val SEARCH_LOGO = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAggAAABXCAYAAABhu71oAAAxqklEQVR42u2deZhkRZX2f7lUdXV103Szo8IICAgCKqAIIiqLoojiwriijqAO6uAyg/OhDuK4juPoNK6A26AooiCbqCCgCCgoiyirQousjUBDN91NV1VmfH+cE09GRUXcvJk3srqqO97nuU9l5RI3bty4cd5z4iw1YwwZGRkZGRkZGS7qeQgyMjIyMjIyfDTzEGRkzBiybgm7Adr6NyMjI2OtoDbDthhqeuAslHjvhdDOtzJjlqKhf1uBZ6Gp7+f5nZGRsd4TBFeLCsGUfL/tkIqshWXMVGLgkoItgE2BYWAZcD+wynkuMhHOyMiYVkznFoO1DhjvPZ8gNPVvzRPy1uRa835vdKE1zlEvIAa1TBoy1jIJbgDjwFzgCOC1wC7AQv1sOfA34LfA6cAv9bdD+ruMjIyMnYCb1wULgi/wfYHdcAhAFZOqSzDajoZmIhaHTBQyphtWyB8CfBHYpsRvLgD+Fbglk4SMjAzFO4CTZztBqDkEoemQhBowAYw53x0FnqCL5jbAPwCbAxvqZ3ZxXK1a1kPAPcBdqnH9Ffh7wEpS9ywMJhOFjLWAps759wOf7/G3K4ED1apg28nIyFg/0QDOU0VjYPJr0ASh7hCEBp0tjVWq4Y8gZpI9gefq3ycD8/o83wPAbcBvgF8B1wH3Op+POMTEJwt5fzdj0ETZAIcBP+6zjaXArkqC81ZZRsb6iycCdwNb6d9ZSxCaqvm3VfNvAs8EXg28SF8PCsuAq4HzgQuVPIA4gg2p9aIdsSpkZKTGCHAjsG2FNk4E3putCBkZ6zVeB3wfOBz40WwlCEP6dxxYALwCeAtwwFoY0DHE2etU4BzgMSUKde2fb1HIyEhJlNvAocC5Fdt6ANgReCQPa0bGeotzdT35gZKFGU0Q6p72bWO7JxDfgTcBxwBPmyGDexvwZeDbiC/DsPbd1cgyUchIBRvS+DnE2bAqngdc7hCPjIyM9QcLEes4uq4soBMSnVyzqUQwdPGz+QsaajWY0OMQXchOmkHkAGAHYDFwLfAGtS6M07F42Gur5bmYkQCWbG6TqL1tnDmakZGxfuGfPeXj6EGdqApBqDnEoKla+BwVtk9GTB/nM1gfg6rYDjgN+DnwVO17wyM9GRmpMJyonXl5KDMy1ks0gf/w3vvQTCMI9YDVAMTMcSRwPfCPs2jQX4SEjx2FWD7aupjXMknISACr6d+fqL2leUgzMtZLHI9s27vYCPjwTCEIfujiMLAGmI/s6X8dyVsw27AhcAqSuW4REnExx7nObM7NqIrfJmhjDRIJkZGRsX5hu4D1wOITwJNmigXBakVDSAKX7ZBsb29eB27Ca4ErgWfotc1lssUkE4WMXmEdCS9hcmKwfnAx8Bc6jrXZVyYjY/3AOV0+P3ttEwQ3C+IwsALYHbgI2GMduhE7AFcAL9RrHMkEIaMCjD4vS5D0ylXw30o4MmnNyFh/8A26O/rvkWB96ZsguJrKEJJHYE/gp0hWp3UNo0p8DlKSMOyMQ/ZLyOj1uWkjW1UfRSxU/eBYJJfHPMLloTMyMtY9/CfwtpLffQ9w3NoiCCBelKsRr//zgY3X4RvTQMw2z0K2G4acBb+R521GCWJgCaXRObMaSbd8aY/tfRCp3zDPIRu1AhKfkZEx+3ECcb+DGD6ViiSUSZTkLnJNxElqc6TWwQ7ryU26D9gHuBNxXLTV9Gya5oyMGKGuea9tiu9h4H3Auym2wF2iD/zFiCOwmxrcViwNZQDN8zIjY3bjVKQcfL84ick5E5ITBJccuNaGC1g76ZLXJn4PPJ/JaZlhcormQRfQKWrf/azm9C1kJWqXaG+2CmTTw5jhadymj/N1e3Zc2Hth82ysArbUefVcJH/IHCRL2o3AZcBVdKKEJrw5B5MLj4XucZWxzEQjI2P6sRPwQ9IkF7wOSTnwl9QEwScHw4jfwWIkbfJ0YBlSjfFeJAf9an1/VBfWrZHQjjnT1B/LyEYii3VsMPtdZGsRjZQCoR8SSL6wavfQ95mihXcbm3YBQSgS5qbE617a87/nEzc3RHiOzqPH9fMRfX9Mj6a+ZxxiimdBCJUxj12D6WO+hX6fSUNGRnqMIlsKxw6g7Y8joZA9RVEVEQTXQ3qOkoM3IJkHB4UJ1ZouQtIg3w48rOee8BamISQH9WZI8Zp9gP0ZfDTFG4HvIeGPE96C2e5DEIUWY98SUO+RIFhB1Cw4hzVPtwPCZSYIAP+aXeHqXoMpEGamhLZvIr+JjUPMSdX/bS1CJtz05LYEui0a5p+7pcTAvU/uuVpd+moC86lbQbKaRy5D15iJQkZGOjwReBfwfpUrg8JjSBTUyZRM2hYjCH4a5RZSd/oqBuOUeAfwTcQh8DZdFJtKTBoFC5at+WAX0VE1y7waycmw5QD6+gCwN+KPMOxoct0Igq9NxhZmExHqfiGsmqc92/EZo7cywENMLq61NoWAO0YNh+QYxMzu98WWErdzwEfDEb7tyBi7969e4j7GUnCPe7+rR66v6TxXLkmoRcieJQeWINg53yK+rYJHDolcb4g84JGuhtcXdzut5rWZC0dlZHRXfBYh9VSegzgsr43t+p8C56lMX0Kn+FNXguBqSHaBXa1ac+r0yQ8A/4NkX3xYzzvXW3i6me19U+4q/bsZ8E7EEWyjxP0+DXEeme8s4HgaXc2bFI9XPOcIUx3erKCZ0OtuIV7u2wC7IntZm+t71sH0EcTp8g7gz2qlWe6dY4K489sgiYErlNwxGwG2VfK3C7JXvwWwiX42rvPnQWQ76s/IHv6teq3ovbJkIiQgxyMkoxc0nfbqEcLyuDcvmoHvtpz72/IE8LC2M1FAKk3Fa2k45LceuVdrAueoR0hORkaGKKzPA16uxwYzoE+PIgmYzkOs9w+UJQg2GdIqpCrj+Yk7dgaSP9pmhRvyhG0vMM5iZjVPu+DvgISHHZK4/y9GPMtHHc075gfQRnJGbOOQCFd79LVId+Fv6k08l04xKeMIlke1D88GXonkbeglumQJUnHzbGRrZ4XTl5YngAZBFureNaFCtI5ks3w58FKk6Fezx7YfRBJe/Qi4EHhIH8qac8/qOq5bIo6CEx5BtscQU9NuN+j4BlyFOLI2A4K15lhoXqDEzVYPrTF1m8Td3nN/Wwd+ouRumPDWliURL1Ni7Pa37t1L1yphCcgEEoL5oDPebmjv46owLNL7s7sSt63ppFh/XOfOh+g/50NGxrqOnVXpfjPpKr2Wwe1IWYQzgZsLNbcAQah72k0NSc7y7IQd/CDwv/raVoBsBzTvXgmCv8gOORrbcYijRipcArxENVhf23bJQlNJ1mmID0e/LO+pKrwbznW11ET1PmCvRBPnc2rRmVBBMxEhB1XIgu9bYcnOKr22gxFH2AMT3q8lOue+qfPNRgU0dHxfjETn9ItPq0Ac1vvia95Den1nAq+qcJ7XI/VC5jtC3fXFGEfqxf+R/hOYHaTze4G2bdeBR4HtkYJshyspKMLhSs7q2aKQkVGIAxEHxecO8ByXIYnaftmL9hZauO1nj6sASkUO2oiT3+eRrQQbE+7ue7f7OEIhhy3EDDqsGvYngLckHOz99VjF5ARKMaypcK7HnNdNZL/oibr4fj8ROQCpqfFV1br3pONJXw9otSkS8ti8AG0dxwNVez03MTlAGfpiJH/HnjqGQ6RLLPR4iWst871uaEWeXd/S0+95/C0Yu52xBvgIEjb1r13IwXRYnjIy1iX8AtgXsfzdk7jtO5GKxc/vhRz4i0wt8JAPI6kbU6CFmMDPQEyRMeFORaLge6+39NgY+A5SjCkVjmZqnoiaJ1BdDbJfzHHu1zLE5H456bdNLJ4N/E61+DE6pvUquf9DxMJm5ZyD5BC/aMAMGsQkfgXiMbzcua5mxXaHAhYt/9qrzoPQs2pN/+62lN0e7AeuT0RdicGoPrcfpVxIccO71pzdMSOjHH6ChO5/M1F7JyE+Wxf18+N6wQPeQvZL90nU0dciJtwNVejEQrRCwr7sEbtG6wW/kS50Rya6ppciTnNr6PgSDGIxtD4KK7Tv5wGbTsNkXayCu+X0oR44ysJ41/S4Tt6fJSSiZfE/yJaD9QUYTtSuS6Ya3rhNVyrkqvVCbF8tOTgL2U7rd33J2wsZGb3hSOAdFdt4MxUzKdYjGp5dxF6X6GLfj+y9LlCh4KcodrMQVjFH+lsVdqvBeCThm0j62qpoAofqNTUcwVALaFNVMIx46b8BOGWaJ+p7gK+oIG04JKhOuSyFvtXBOiNOIE5uFyckob3iXUhc8OoEgrvmafR1b5waibRp17nSnfcuAalqEbHbPg3gB0hYb1VLR0ZGRm84hf6txAcgFvPK2k4IY8ge90sTXORZwImIU5UlBzaMrlXCAtAvQYDwVoVNW3sCYmquilco8XFjw2NkoV8sR/wMTltLE/UdwMfoFKxyveFrEatCPUA6bUbOcaQA1gVI+OLaxFF6fcsSkEU8QlAPkKSq87zlaeU1b97FQid7gc3eeCLiZ5N6fcnIyCiHC/ogCQciTsaVUQ9oe3bfcH8khr4KViLRAzWHGLgZEd3kKoNwZHKtCdb5yi6w46RJabkb4tz3eMQik2Kx3DgFG6yIDyHbRCs8q0gRQfDJgo1Y2R3Za9tyhjyEX6B6Bs66RxAGhVBSLj+Fc9U+LEciLao69dYyUcjISEISypY3OBKxyiZBPUIULAupis8gmRFtMhtfm49p/qnIQZup8d7WI3sU+A0S0ldVc3w2nSgF31kxxYI9TP8haynxJSQawCdDJkCIXM3WZsV8HMnRcAHT40NRFqNU33KqBYR1yEej6hwvqjnhnrPKeRYBn00wrk1vbDIyMiav62Wdlr+IWOOLcCrpnBuDxMCmVV5I9X3h+4Bv6SC0Cxa76QiBCm012Pj+k6ieQW93JjtdwuRthgZpfBHWNjZGtmZaBVph3btmNwnUhkho5uYz8NoaiX4/aAvCRAExaNC742gI70KsYoNQQDIyMgTPR8IPy+IIxCofwjLSOd9PeYBdrWcMSYbylIptn4HEc84hnKcgFN44KHIQslC0lL1dg8TGV8HOdBIm2XFtB6wI6wKOQHKIW8fMmjePfOFlEzutQhwCd11HH/a6R5B8/4uUfja+hca3YJgEC9cgFJCMjIwOjkYc+Mtilf4mhCPprQZP6QfY976GNBURz9L22l2E9tqETYt7dsV2dlTtek0B+VqXFsgjnfErCt+ziZAeQzIVHrUOP+zTRQBD2ziptzFSkvOZ1qeMjJmAbZG8QAcgqdfL4jtI4iMXfwJ+PMhFzS/6snvFdm/QTo/O8IXB7p1fUZF9bYRkllvD1L3odXGBfJ1er6266W4n+Bp0C7EifXIdf+Bra+F8ReecCbkHWjOoLxkZMwVDSG0YiwuRgnplcbz3/wmD1KBdk6TNu75DxXavQvK2zyuhWUw3GXAX2LYKL1vZcKcK7W/N5MI0tWm+5oeAW/RvTcd+a6pvFYUwH3Fi/SaTt1ZCuS1WIPUDnjmg674duBYpOnIPsvUxgmQj2wnJtfCUaZhftRIatElAJOrOs9uKnHOmkNHxTBAyMiZhByTRnevj8yTgJiSc8U8l2jgNyU0zD/g7kmNoYATB1zrmA0+o2O7vmT4HxKpoIGFdN1ckCFs6C3jLG9PWAPt/FpLM5lpgKZ1okaZOoCcj5v1/Im3OgQOA/6NTidEKJ//aG8C7E1/zGFKw6DSkKNEyOuGz7pybg3jk7wK8GqkDMm+WLzDdtjLMNMy5bmhrPyfIyMhoIgXQjkYS68UUzD8iEV5fBX5O3Hm+hTh7v4UBh783Pa1mHNgEMZlXwV/ohFrNRJIQMs8uqdjmxk7b9YClIrUWdSWSY+Ia/d+GzLikb40y0muAbyBZET+U6PzPUuE7weSwOvu6jnjcPo+0mRJ/iIQk3qTXOuwI/VD9gzU6Vr9GwjTfB7xtGuZYyuqXPkGIbS+0nGPQWIkUbrpJn537kWyfY7qODOuCB9n/ICNjgnIF1GwSwW7PjCUI5w2aIOBpf6NqRegXK4B76ew/z5bF4b6Kv9+IcIjbIMjBN+h4vy7wBEM7oEWPqqA8HtlK+VaCPmwP/ANwK5PLQvuOc/+Y8LrfBZys17SBoy2PO3PYT05V1+83gLuQ3OQ/1zGcPwsXmmYBIZmO6ok3AF9DkrHcjaSpzgQgI6NY6F+kx3ZItdqdve/cgWwx3FKyzWuUpF87HYuN+4CPUq5iWwyP0tkHh5m5/+jnsofqqXbnBMjBBB0TfKpx+IEKuQ3oFDwyBWNtCcoQkn/gu8AWwKcT9GUb1SAbDsF0C/RsTJp03SB+DKcjOTpsyuxu99gdd1u6eoGy778g5rzNE84pX1ATsGik8EGoRa61TPGyfjGuBPPr+qzMUWI47FkvjENU8xZDRsZk3A48HbiRjq/fEmQbdHUP7SxFtpeXD7KzfigeVC9Hu0oXk1qBhrO2EYoVr9o3t+BUUSnrKrgH+IAuyi0lB+PEy12712W/vwhxcLkmQX+eRKfSo5vzYUgF8l6k8Xt4r0MOxplaw8Mv0uVm0HStKmM6BguUeb+MeOKRfuZUyu8VPbOmy7OVOqz2b4hT6uf1/4V6n8d1TMfoZCm1R4uMjIyYRcHNVHxwj+TAKmDnD7qjrjZiF/lGgoufjYvD3ATEyJTQMKvgv5DtG1sNse0IwVaAmLjnbtFx5FuN1B+oiid457Im/ab2Y+8E5zgHqWq2QAVRO8FhScLv6S1RyUzGoMj3nYjp8xolBjZVecsb01aAqGZkZIRxFxJ98HOkHEE/uHLQnfRzpVuHuioYYrJn+0xCkVa1WcW2H3UWyUEQpIdUWLr7/UXCoR0hhGOIefgSJRtVIlY2cqwT7vjWlXA9q+I1r0byJ8RCRsvM1VhdgjHEB+HbSHTD8wc4t0Kl1FOSglBdhlSpvd+G+JksZPJ2lnuuViYGGRk942tUs9jfPR0WBHeRqdExW/eLBXQcyGa6xuUuaFVDOx9whFbM3F8FV+uEGCYcX9/tXK7JvY7sYV1VsU/znWt2zz+hAmWniu2fjURhjAxoPtlQvK/PokVlOp+rk4BL9ZleQ3j7qhWY75kkZGR0x2WI4+KMhR+KWEfS4q6o0OYixPGr3UWDmynkwMZsV00Odb+n1Rqm5gWoguucvsbIgYkQlJAvRBtxMKyChteuvfY1apGp6gB4hmedqHkkLHY/254lJRRJYuflfOByJUyzQXC3KY5YCKVe7vc836ZTidV4c3qiy1zLyMgohvXdmdEEwdUua8AjSDxzvxhGMteFhNnarEdQiyymNvfD9hXbXxpYwFMulrd4/Y4t6kWHL8hvT0i4XAE8gSSOqhINcy/iSDjC5CRINW/emi4kMDYX7DFHyd3lA5pzqed8qPDZIM77G89641qgXMfX6Sq6lpGRsZYIgqv5PoJ4y1fB7l0E2UwpXmT3T59KtS2GVYj5v8nkanvWqz/Ftd7vaL1l2gtpzcYTtH9PKLBcgTFOJ3FUv7gJeNCzUqQSyjWPtLaR+P7ZBN8Z1S3znGK+/UotQfXA+PsROrMla2pGRkYfBMEVJu0EmuU+iJNa2ztXLbJQTwcRCAkO66R5cMX271BhO+IQg9TXutJp1zcvlzG526PmCJPHE42rCQiQqgThNjqhP1XqGBRZERrO3Lxjlj/LdoxSZTC9ySO8sfDZbDnIyFgPLAj+4lAFe9FJ/FCbgRYEe/4xxAHrVRXbu1mtCEOO8PWPKtdrk86UacPV6IrM79Z6UnUcY+2PVGz7QYrzOvRCBrqNVx2xnA1iLNamhaEK/kp4W84lpLMpU2pGRsYMIQhNJMWuCZABP+SrqvDstmjXA+es0QkXfBmwY8XzXOuMZ4gYVHUcM4HFOOSQ12Kqk2Q3olAFjQLCV9X5ZsIRRmWvpdv1FKW9HptlBMEUXGNVrX4ZYhGre4TTdU7MxCAjYz0jCFag/5nqKRyPAJ6I7EfXmWzanm4LQujcE6rl/nuC9n9LJ9VyKOa96rW2PcFPF6JQRqCkiLBoMDmLonu9VbcvNigxd0PEs9tvYkRtJPGzFCMw9QHN8V4sLd2wgk4k04RnLcjRChkZ6wmagUVmBPEgvxnZKugXmyPlLT+C+COMBwRaPZG2GdPm6p4wsQmchnQBfD+wW8Vz3Ybk1R4pEOKD1hxNwrZ6FYq+c5w9Hq3Y9pNKCFO/tHatz7nSpnoejJmGKvfWplCebhLwTGBf4GlIuPQYknHuN8BPmJl1XTLieA7wXMRCu0CVhruR+P8L8/AMBFshGRqtYtlEdgTeXJUguKbwlUjY114VO3ssEst+s5KElkMMXCenlKWhfa9rN5Kgpte8Eolc+HiC852L7JdvFNHIy2r4ZQhPLNdBKAOmmzNgUBabhkMQ3OiNBtUtUDsihcOMttdy7qd73bUu86ZW4hraTK2u1o+VJzUBK5rfISdY14JTdUsrZJ0YxNbCBkrU366kMIblwH8C/5NlwIzGFsC/AW8l7qj8YWQL6zikqmpGOrySqRls+3bArkcWgRppCkEMA19GzO+hfXl3MUvti+Cbky1RsP06GZiX4Dw/VouEG1HQIhxVMCjLwdqyIPj3zr4eQnJpVCFFTwO2dixP/pypBQhgmf6GfCVGSVM3YqZbBvohpYPEUUquP9aFHKAa6OeYXVkv1zccC9wH/Cvdo5g21Xv5qTxsSXFI4L3vpiAI7oI5AlwB/DpBh/dV5r9cBbMrTGoRoV6reD0xAjKEZIr8HPC8BNd2KeKgOEqnSJUrtP1926oaai8plk2BJphyH9lNkuRmpnyYahk55wD7I2ZJ1wJUi1gOYs6oBIipOzdWqvVgz2kSurUE413mPCZBP2uB/1PNm1P0GO7xd0cCh2U50BeOUKH8FVWQvkx3X5+yOBf4bB+/Ow7ZisiojqaumT4uS2VBcE3h48C3EnX8/cAxSMGhZkD7qwc00UZkYfcXrXrB91wiMqxC61jg3Ymu6xQkmYw/fqHshdOh5cXCAg1pfRe6kZQm4gn/UMX2364LWCsg9GL3OjTHY8WSGkpA3jiLFoF2iWe6yBmzVxLib2+lsCx8Ta0HMayguPztJ7Is6Av/qwTraH223lmRxLvk4NCCzx+lOErohHxrkmA/pvoVXkWFEO56ZMG3kQdnUj3k0eILKpiX0fEFCGktRaGCfnbCbt93BcRDwAeQkskpcAPiODVKcTTATHCsGhRJiZWWbqrFqGryod2At2hbc4jvu/eSPdHOmWG1HjwTeMc6tlCkqscA6bcaXqqCycefgTcgac9twbe9CJfCPS3Lgp6xM53qqxaLE7R7VIQcXAe8AnE2Xajr5AF0itpZrKLjVJdRDYcF3vtJVZNESGtoIeb45cCX1CSVAl9CcvR/gs7ebywBkOsUFUr32ggsYm5myIZe32P6+jOkCWl0H67l+gCMUy4Gv8oi7fs4lNUCa4E+WEe/qmGOfg2GtnPO1cj2y4EVz/FpxGH2FsRnZE1EyzUe8Wx7JMJ93dTP5wAnBsjqTEaZeVZ1KyNmdTIJCO8XAu9dxtRy2y2kgum+jlBZjGxX+rVidqGznddEMsGuBrbV+bcH4t3d1LZ+C3w/YuHaWwXZTkpWxhEn6zP1d71gSM+/D+J0u6Fq0nciqax/ogIS4Mm6HrYdy5ab0XZUr2fCaftWRzN/GvACvdbtkT3+V2rftyG8D70UKVJnfagmIoSsCCGn0R8Arwvcz0uAFyJRX9YS9GlnDIqwq96XXRFHyAbiv3IdcF4f/QbxkzgA2eLYVsf4MW3rYiZXWtzJU4AeQvwtLLbQ+TLhEPQbnc/30bn8DKRW0Sodi9DzvKnOmz31Xi7U+bwEuFKvd1ngd6GMwN/Wv3vosa3KrJXAX4CfU5Q52RjjHzU9GnosMMb8yaTFT4wxu+j5Ro0xC40x840x85xj1Bgz1xgzYowZNsYMOX1q6P/D+vlc/f6o/nYD/Qw9zyWJ+3+1nmMDHR+/7+6xQPtxaoXzTRhjdjXG1PVam3r9TR2Luh61wGE/c8dtVPv07IrjcL6O80Z6DxfosUj7dlii8f6jMWYLvdcbOeM9PzJvRr35YF/Pd/o6Yoz5TsI58RUd00XO3HCPRXofzql4nkP1PAsCc22+3o+tjTFLK5zjNh0nO272+asH1oteju0i59uiy+9eb4zZNvLZPwbaO0PXmG54u9PO0caYu7t8/5SS17mpMWaxMWZVl/bGjDHH6Pd9/Npr8yuB7zzNGPMmY8ztkTXqf0v0wcUferyfzw200dJ1puh3b9ZrLnOOYyLX5+McnbNl2txN50g33G+M2d8Y88LAZx/32rzF+/xRY8wmxpj/MMY8GPj9NwL9OsgYc2EP682o89snBb7zmDHmhBLz+ruxsap30URsuNonB2Bm/K3uPS3QPZI24hw5h47/gb+37G4j+Hvew3q0dF9tU+339crUUuI/lQHadMVlsv3VE2iOfo2FbiWdY9pg1egHv203kU5bta45uv/1twTjvYtqW1uq9mjvdSiVtR8CacfezpHH9P1TgDdNk2bvjk9rgOfxr7+KxWoQpZyfGnl/uy6/+37BdlXIrHq4rjHdcDLi9X25WkmfWMKc/r4u3/k3tVIcg4R2d7MwLKaTidXF2SWu83TgO6oVhixvLyvRBxe9mvp3jKxz23b53al0LxR3qFo4FpdoD+DlqvlvWfCdhj73f9A50g2bqyXhjC6m+ydExuJ6lRWhiI4Pe8+FzQ1xUMmxP1rlph2bFwW+Mw/4aIl5/cbAfIsKLXeBaekE+6GaIlLCdv56JB/BNirYl6uAsY6FQ3pjh3SRb+pr+39Nzc6PqNDeXonBH4APeVsRKfB1nRzz6JQhJiKcUwofM4B2UkRWtAIkyZLL+4CfJRqD3YHfAa+nk+nPnxfWP8USzCFnDo2rWW43vX9vYjAoihRJcQ9rJe6tSXSO0L2tglhujMuB/9ejMLM4qGKfzkeS+ZTFcZH362qS/u8++hAK8TzXeb1zRPDtEmnvDt3G2K7HflzQ4/djWwN/VAHWr1L0Fb3+zfrYMvhp5LMnq4n+qD76s4n3/0pVfiwOCPxmQYFg/jFSnRfgPboN1E9U3dmOAla1ntArdAuiL622rsI2dcZDy9I+okThLMSB6am6GD2ii8pKnYyr9Vjl/G3qg/IenVTXa183HkBf/wYcrwLH1ZgHHbEwqCiIqu1ORK7daqB1JZepsDHwPV0EDtZ78JDOkTXevWgh+7iPKpnYUbWR3zDYnAepte5+z5+aiKRo80p9lolovMuQ0LtderAsbdLlef2VEpCytTb+qFrjjZHPN0P8GXxLQJG/zQrg90hY9K0l+nAP4rRp8eKSfX9Ij/fTu9V0lfaxF8SyIc5RIf8gEvrYC1E5R8lFCDcCP1KL0tWR7zxdrQkutkd8mLaK/OY+nSO/QjI9dsPF3vNwWA/35wE6uR9OBL4Y+W4LcYT/OZJywI/qOQWpdzShCtGBXdbpaxEfkBsLvjfF6lbGOcvmRfgD8EHg8wNa2Jpq7jvEmQx/0AflXsQ0bLPqLVTWvb1qhE+ZpsX3SJ1M8+hEeviLs2vOcklY1bj0MtsEodeu6T21R3q7wMJhdJx+o2x7r4TnPUCPP6k14Nc6Tx5WQdAA5uuCsBvwEp38s8kZMQZ3XrUKrBZVyHx9QAShBbymQMubA7xLjwtUcbiuoL2XR95fgkS//NrT6P5UICS+jGx5Pui8dzRhB+0FAYHx9Agh+qRerzt+OyFOg7uXFLwvKxiDuxAH7POZvJ23lfbrKQGSvgKJl59w1ohH+rifDwNvA74Z+XwRElZ+rPbhIxQ7E34nck+/iuSu8beZnqVCb773/hsdC8wCXX/mBNo9Q8fuuoBV6nSmRn1Y/Mhbm1/ShRQv1n66c+tTwL8Evn8nYlE/3SPTQ0r8/kvH413OZ8+JXB/IVsZir609lGD58muqxaPAkaPuOLWNqJPViDHmdLN+4hjHqXIocgzrMdc5NtDffbfCuceNMTtrOyMFjolFTqfWYbGp/cIYs0fFMfmhMyZzAw6CC/Wcr5+G+7PSGHOXOjT91Rjz8DTPjy8XOA+6zqpnVTzPYdrOwoBD71ydG1sYY+6tcI471OHLzulGwfzq5zioh/tT5Bh4VeD79+gzEvr+5yLnOLbgHCFs5Xz+4S7rBQXP5UOR377K+d7cgrH5WomxfnXEiZOEx+uNMWtK3s//irTx1sB3HzfGPKfEuYucLS+MrKcHdml3l4JrcJ1q9y743j9H2n5V5PuLS4z1NoH3Ph5p7wUF7XyvzPm7OSlaU+2Eo5n9C7IXvD7h02oOcotOxZy4rPbWcg7fulDFbNyOWBHKlEG2r1vTMGY1HasFqt1cNuDzjapVaVvgH1R7mUmwFpyqPjH1Hs43U3EREhb2UbUMFuEo1fx9/4T5wLMD338N8UqioayBvyfuNzA/8N6YWjStxhVK2nSErhfd7k8sEd0vnNexrYKvAv9cYqzfEnjvrMT38/uIU/jnS1iuPqimfN8i862AtekpdA8tvTiyFlgLU8hH5ZneGIfwp4icu5WO/0DQLO+M+9cC74+opcTHx4D3lhjrJYH3XhF47xPALwvaGQ+8d3uvi40rWOwe3iO693Eb6wcWIz4NI3TyHZgAkZruLIow88rumgLT8nHr+DypFZjnQ99LMcYxP4eyuTJ62dpKPc/G6Hh4v5PJe+4+nobsTbt4fuB71+iWVgyhdNonFHw/VMDremdsQ789lfK57+8PvHcFk505Q9sLd3gm5qL7F/Ju/9kA5v9yOjUYPoD4UcSwH5OLNB0b+M4EcJKSiUsCxy9VyIccK+1WS4j4HanCvwzuKjF2h0a2IE6NtHmcQ2BcQnhCn+O+JZIbwhf+H+vyu9DcvrYfbcRdIMZ0L+RviJPYn9fxRf+zSFjTCFPrKpSpddB2GHUKHwQSLNgpvd1D7boEyT7oI7rndfw6PFdCdUAGQRDwLEntgrk4G8jnGBJuuINq/7Gw2IOQJDMWrwx85/8KzrOAqXv+YxRnmgslnrGWsOGIdt5LMrYnB97z+xNyUPy3ku3vzdS96WupkHq3JFH4AmLNextTk1pZvI1OZMbbA5/PUe18P7Wi+MfzET+kPSJCfDOdUy6WEveXCGG7LtaXTQn7nryvoM3QtX6gwniHnBPP62LJGYmQ5aurEAS76K/Rh2MJ4ujyx3V0wT9OH/ZhOt76oYXTdDlSLdgTnkBIseAPIg20az1x58x8xNHo/HV0vrihge0ImUspdE1iwhGyQEy3hepMZHsoJrSf00WzLppbIU360i79CZ3Dhns/S5UlF3+IWAV6ad914NyaqTkAHkXC5MrgpV3aHzS+pUQhFnGwIxKFsnni855EOM/Bj3poIyT8VzF5qzQ0py4osJ5sy9Rw1aUVZejLSpBMH6GwzIsJRPr0sp/pJucZU8F5t5KEX7DuYAzxgv2MMq1UYWNV0ZoFY9fyXrccYWP3vP6JcGKYtY0LZsn8bAWI2KBIXsuzBk0XDu9y7bsEhMrfCO/PFgnL8wq+P19JgD8uV+rrXQO/ub2Ha3y5kiEXy5AtDItDu2iw/QiP6Z7nq4FXRz57LKKBo+vFhP4NHVZps99Z7ZCD5YSrGvZSVyhkCbokcA9DJDeGUKKwv1Yc34MKSGwMh5YlFb0ksvBJwoQy6Af14fviOkAObkJMV9+jUycidO2x/4s0yxS58SHNFkM/979o/rQjgstNpGTZ6cNI3PCNM+i+f4/q2UJNYK74xyAIgt+2dYSsMt9SWxBqSHjWGSW/H3PkvK5Ac7uoS5sH96hNvzBicbDJgUIhcJuUvL55dHLkFy3SIeezc0ueY5OA8F3uEJwqmIs44JWt0RMLL76BcAKoHyNbDAt1rPxjQ12fG/rXvjeXjuPmhoF2yyZeehbiT9FtvhzQ4zycH7FU9Is9meqMfTPF/h+x5+dnVQlCSGCN0yl8cwzivfvwLCUHX0H2u67SSTcWEHbdFkz/81TmX0OaaIgYeUkhtEJbC76gHNMH/y7VbmaCJeEaxFN+TgKtu4xmbxKMNXSyeA7CgtAije8MSKXMBxDv9cN1jShD2AhYCGwin5f0KDh3CgiiJRRXG311F+0wlBVyvxJCaBHiHb+oyzU0keJLPn5Vctxf3CMhKotjVSl8J5InolsxtmGkeJOP3+l6EEpgtb/Ou5UR68Fq/bu3974bvRJKyHVkSaF7ReQzVzN/BlOT8d1K2LHR4oHAe9sihZz6IVmH9mgVA8lYvE2gXzenJAiugGnp3xHEe3dvZtc+801IcqZ360M/VyetKdD8yhAFOz4pyu4OysybksDE/C78/8d1jO9UkvDTtXjvb1ChtToBQXCTFhVZDqqO+YR3HtcZdsLT/tfmfNsYcWI+ydOsT0W277b2xmRrxIHrjsjC9x5HCzuwR82tn4X04C4C4obI7y4lXDugiTjm3UWnMqCPXzqv92Wqj8O1hKv4hRAKAV3q/f+kHu7n9vr7zzLZC/8iJMrrCZ5c2Q5x1rsn0hd7P0PZGzdEtkJGI305CMl8eCUSCRMj/gSu9wy1OPjYSNv6XWDcLaF0t5AO62NOxRSinxaQhJ1Vnt4S+OyQElYoH6Ftp3N6Nf2UFQrugjKuN/R2NY29Hgm12I6ZiRVINqsvKtu02RHHAovjIHPoTzeMp+2m1Jpj1+wWT3JJwoMqoI9XDXM68WvgDUoKRxKPRcgZNFVNkHaEgNW8+9uqeI5agucrlrXw3/VYoc/bSGTRtjjJWXz3i2jVq3skCEXE9KmEfRzu8ObPaqbmZ9hZ18BLkS2Rtrb3wi7XeAOTCxgd0ocAchFy/DtGtccG4v2/sof1eVmBdeSTejyqJHWU4roax9NxXLwDce70t0NeglijT0ec+OqI38eBnjXoP1T7/X7AChUK9Ttchfv5ep+GkOiWbrUQfKU35NPSzb9jObJ94kfgLFCrxXU6b5Yh/ikvYHKW4GPo5NdYyNQIjnG6byH1tm2VKJOWzdTX1CxmtgzlxsaY/1cxq1tqLDfG/LeWx8TJLDg0gIxxNW0XY8z/VcwS+MTE/cIY8wwtz9ovvtfjOevOPLFlp23WuxdpBrTpwGedTISb6H0/qGKbn9PrsJkHm94xN1EmxRc487buZdSsOyWn/1zhHNeUKNlb5khR7vvLXptf6jET4kik3dGC37wv8P2TI6WIU+FjXtu3Bb6zew9jf3LFLJWh4+gE13l8oN19E7S7MNDumQnvz4ucdhdEsjMOlxjDLSv2Y2tt5/DAZxd0OfeQlhj3saCfcs/9ah5jSFjbXNUQPqP7Nf/C2t1z/guSC3w33Ue7RzUXtL+tBKbZIm3dVGwndb/Qe1VlDrT6vAbjzJWWahwXIlX13kuaEtEh/AJxQv2gnnfI2SJL5RvgJ8oisTUqNJ9MZBuiX1R1crQ4m8llbXvBcsRf4d3e+wd2Mf372CdiPVrVo8UhFFp4YpF5tke41oEt1aTv4sEe188y0Q699v2rSI6DfrBUxzW0JXA5/ecCuAbJjPhI4LMjKPYz6QVueON+ke2hMgXB7ov8vuwaYy0+L+/jnu8V2D75HfEqq8kIQsir35rqrSn5S9rBAxCHwDungRTci+x5vlLNMZ9EwkqGdREcY/I+7iDQdhY8dGGaKDifu588pmajpQPq3+NIqOoyJXPW+ceev+W8to5Aa9Q0OcbUPc1e54nrvDiibZ+oD/zRunBUxXLESeoliOPWZcg+tt0WM45QfVjHYqX2ZSxw/XYMbDXRR52/UBzpgjNmj2kba5xzrXHatu0/pn36O+JMtKoEAZvQub9Cf7+Gyem/7dxaqePzkC5cdyJ75LcnJKSfQrymy0atLEFykGzK1IyEOyGx8/5Wxg0F7YUqAxbFwy8iHCL3y8j3D+tBaC5RobUisPC7e/GviWyj9IKfIQmoivCrPu7nB7R/S0p+/1YleVtQ7Jv2BaRk8QMl271atwv2ZHJoqItVdMq7l8HlhJNfXcFkB8i3lySQRdubO/awvj2sz9EiOrk7XhtRgIrw1p62F4CaMQML8XczytnQK7c2wTyHMOyNpFPdrOI570PSaF6tguB6Z8INeaRgurGIjudywxkXPyzOHSPr5NhCErAMot+bOoSp4fTJLeXsaqmutr2CePnesqh719pwhLIt5b2fzpUdkX3tjYj7z0yooPs94kB1MZ1Y4xE6jrV15z4YJbJbMLnqZcsTqu7evB+t8khg4ce7NhAHrPnOedpMDZF074FLMmoq0FslrBEL9XrtfW06fXdJ6IQ392wfVpI+QmIP1SJ31Wd9WMfsbr1fl1Acq74l4jy4RvvWVMtgUXrlg5D9eDuPm6ppxWpAzFPBY8ljXZ+9bovvNio49kccLoe1n3cj9QTOpVM34DV0srM2lZS5BOSZuh62nLXrSr3WXnEQEpGxsbOOXKtCaknF+7mvEu9dtP26jutdSDTYpfSebbcGvE6J19P1Wa+pkLxV+31mH5aB5yA5WPbWudfQOX67EqVzHaLxVjqO6k2dm66X/8GI423bWc/P7GKViuG5wJuR0MqtEGfpVTqG16iVJ+Qv8wZnnbDjfnaXc+2POGqOO2vS+RRk1hwkQQjdeNd86Wacq+tDvBWSftQem9GJbx12LBPL9aKW6kRZokLhPp1I9qKG9eGy2uJ01EfIqEYo7cRt6n1ymbst9b1Q58ZGiINPU7/3kC7I9znCuq4PnXEEYM0T3DWPmA3KolTP8y8jI2PWLMrTSBBCwqDhaIITjsYU0766LdxNJQR1TyMaZNa5fkiS/95MEhp+H81aOH/dOW/d+b/MfazpPGhQvH0USmDlvvY1+3bBPTR9zH0/ssMMYNxrnpWGyPVlZGRkzCiC4Av/OlMr4cUSFPmLu2+aJbK4Z8x+1JmaXyJUzKpdYg7GHPFSOJZmZGRkZIKQYMEvq5l162wt8N28yK+jc7fL56ZCG3nOZGRk5EV2BhAEXwMMLeC9LvZ5gc/IyMjIyFgHCEJGRkZGRkbGDML/B72E3DN+AMWiAAAAAElFTkSuQmCC"

private const val SVG_SEARCH =
    "<svg viewBox='0 0 24 24'><circle cx='11' cy='11' r='6.5'/><path d='M16 16l4.5 4.5'/></svg>"
private const val SVG_SHIELD =
    "<svg viewBox='0 0 24 24'><path d='M12 3l7 3v5.5c0 4.2-2.9 7.6-7 9.5-4.1-1.9-7-5.3-7-9.5V6z'/></svg>"
private const val SVG_FILM =
    "<svg viewBox='0 0 24 24'><rect x='3.5' y='5' width='17' height='14' rx='3.5'/><path d='M10.5 9.3l4 2.7-4 2.7z'/></svg>"
private const val SVG_PLAY =
    "<svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='9'/><path d='M10 8.8l5 3.2-5 3.2z'/></svg>"
private const val SVG_ARCHIVE =
    "<svg viewBox='0 0 24 24'><rect x='3.5' y='4.5' width='17' height='4.5' rx='1.5'/><path d='M5.5 9v8.5a2 2 0 002 2h9a2 2 0 002-2V9M10 13h4'/></svg>"
private const val SVG_BOOK =
    "<svg viewBox='0 0 24 24'><path d='M4 5.5A1.5 1.5 0 015.5 4H19v13H5.5A1.5 1.5 0 004 18.5z'/><path d='M4 18.5A1.5 1.5 0 005.5 20H19v-3'/></svg>"
private const val SVG_WARN =
    "<svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='9'/><path d='M12 7.5v5.5M12 16.4v.1'/></svg>"

private val START_EDIT_JS = """
(function(){var b=document.body,t=null,sx=0,sy=0,lp=false;
function qq(e){return e.target&&e.target.closest?e.target.closest('.q'):null}
document.addEventListener('pointerdown',function(e){var el=qq(e);if(!el||el.classList.contains('qp')||e.target.closest('.mn'))return;sx=e.clientX;sy=e.clientY;clearTimeout(t);t=setTimeout(function(){lp=true;b.classList.add('edit');try{if(navigator.vibrate)navigator.vibrate(15)}catch(x){}setTimeout(function(){lp=false},700)},500)},true);
document.addEventListener('pointermove',function(e){if(t&&(Math.abs(e.clientX-sx)>10||Math.abs(e.clientY-sy)>10)){clearTimeout(t);t=null}},true);
['pointerup','pointercancel'].forEach(function(n){document.addEventListener(n,function(){clearTimeout(t);t=null},true)});
document.addEventListener('click',function(e){
var m=e.target.closest?e.target.closest('.mn'):null;
if(m&&b.classList.contains('edit')){e.preventDefault();e.stopPropagation();location.href='https://onair.start/do/delsite?u='+encodeURIComponent(m.getAttribute('data-u'));return}
if(lp){e.preventDefault();e.stopPropagation();return}
if(b.classList.contains('edit')){if(qq(e)){e.preventDefault();e.stopPropagation()}else b.classList.remove('edit')}
},true);
document.addEventListener('contextmenu',function(e){e.preventDefault()});
})();
"""

private val START_JS = """
(function(){
var W0=innerWidth,H0=innerHeight;
function fixH(){if(innerWidth!==W0){W0=innerWidth;H0=innerHeight}else if(innerHeight>H0)H0=innerHeight;document.documentElement.style.setProperty('--H',H0+'px')}
fixH();addEventListener('resize',fixH);
function rip(el,e){var r=el.getBoundingClientRect(),d=Math.max(r.width,r.height)*1.5,s=document.createElement('span');s.className='rp';s.style.cssText='width:'+d+'px;height:'+d+'px;left:'+(e.clientX-r.left-d/2)+'px;top:'+(e.clientY-r.top-d/2)+'px';el.appendChild(s);setTimeout(function(){if(s.parentNode)s.parentNode.removeChild(s)},700)}
document.addEventListener('pointerdown',function(e){
var t=e.target.closest?e.target.closest('.fx'):null;if(t)rip(t,e);
var o=e.target.closest?e.target.closest('.orbb'):null;
if(o){o.classList.remove('bump');void o.offsetWidth;o.classList.add('bump')}
},{passive:true});
})();
"""

// YouTube without ads (like Brave): removes ad data from the player answers, hides ad boxes, skips what is left.
private val YT_JS = """
(function(){
if(window.__onairYt)return;window.__onairYt=1;
var h=location.hostname;if(!/(^|\.)youtube\.com${'$'}/.test(h))return;
var K=['adPlacements','playerAds','adSlots','adBreakHeartbeatParams'];
function clean(o){try{if(o&&typeof o==='object'){for(var i=0;i<K.length;i++)if(K[i] in o)delete o[K[i]];if(o.playerResponse)clean(o.playerResponse);if(o.auxiliaryUi)0}}catch(e){}return o}
try{var jp=JSON.parse;JSON.parse=function(){return clean(jp.apply(this,arguments))}}catch(e){}
try{var pr;Object.defineProperty(window,'ytInitialPlayerResponse',{configurable:true,get:function(){return pr},set:function(v){pr=clean(v)}})}catch(e){}
try{var rj=Response.prototype.json;Response.prototype.json=function(){return rj.apply(this,arguments).then(clean)}}catch(e){}
try{var st=document.createElement('style');st.textContent='.ytp-ad-module,.ytp-ad-overlay-container,.ytp-ad-image-overlay,.video-ads,ytd-ad-slot-renderer,ytd-in-feed-ad-layout-renderer,ytd-display-ad-renderer,ytd-promoted-sparkles-web-renderer,ytd-banner-promo-renderer,ytd-statement-banner-renderer,#masthead-ad,#player-ads,ytm-promoted-sparkles-web-renderer,ytm-companion-ad-renderer,ad-slot-renderer,.ytm-promoted-video-renderer{display:none!important}';(document.head||document.documentElement).appendChild(st)}catch(e){}
setInterval(function(){try{
var pl=document.querySelector('.html5-video-player');
var ad=pl&&(pl.classList.contains('ad-showing')||pl.classList.contains('ad-interrupting'));
if(!ad)return;
var b=document.querySelector('.ytp-skip-ad-button,.ytp-ad-skip-button,.ytp-ad-skip-button-modern,.ytp-ad-skip-button-container button');if(b)b.click();
var v=document.querySelector('video.html5-main-video,video');
if(v&&isFinite(v.duration)&&v.duration>0){v.muted=true;v.playbackRate=16;v.currentTime=v.duration-0.05}
}catch(e){}},300);
// Onair look: RED liquid glass. The style tag is put back whenever the page removes it, so the look never goes away.
var ONX_CSS=[
// colours: YouTube's own colours are made see-through, so the red moving background of Onair shows behind every box
':root,html,html[dark],[dark]{--yt-spec-base-background:transparent!important;--yt-spec-general-background-a:transparent!important;--yt-spec-general-background-b:transparent!important;--yt-spec-general-background-c:transparent!important;--yt-spec-raised-background:rgba(255,255,255,.08)!important;--yt-spec-menu-background:rgba(255,255,255,.06)!important;--yt-spec-text-primary:#f4f2ee!important;--yt-spec-text-secondary:#b9b7b2!important;--yt-spec-badge-chip-background:rgba(255,255,255,.12)!important;--yt-spec-10-percent-layer:rgba(255,255,255,.12)!important;--yt-spec-call-to-action:#f2efe9!important}',
'html{background:#070304!important}',
'body,ytm-app{background:transparent!important}',
'*{-webkit-tap-highlight-color:transparent}',
// ---- the red moving background (same slow drifting glows as the Onair home page)
'#onx-bg{position:fixed;left:0;right:0;top:0;bottom:0;z-index:-1;pointer-events:none;overflow:hidden}',
'#onx-bg b{position:absolute;pointer-events:none;will-change:transform,opacity}',
'#onx-bg .a{left:-20%;bottom:-8%;width:140%;height:52%;background:radial-gradient(closest-side,rgba(255,40,60,.42),rgba(255,40,60,.15) 55%,rgba(255,40,60,0));animation:onxGa 15s ease-in-out infinite alternate}',
'#onx-bg .b{right:-35%;top:40%;width:100%;height:34%;background:radial-gradient(closest-side,rgba(255,30,50,.32),rgba(255,30,50,0));animation:onxGb 19s ease-in-out infinite alternate}',
'#onx-bg .c{left:-30%;top:-8%;width:120%;height:38%;background:radial-gradient(closest-side,rgba(255,50,70,.30),rgba(255,50,70,0));animation:onxGc 17s ease-in-out infinite alternate}',
'@keyframes onxGa{from{transform:translate(-4%,3%) scale(.96);opacity:.6}to{transform:translate(6%,-6%) scale(1.06);opacity:1}}',
'@keyframes onxGb{from{transform:translate(0,0) scale(1.04);opacity:.9}to{transform:translate(-8%,6%) scale(.9);opacity:.5}}',
'@keyframes onxGc{from{transform:translate(6%,0) scale(1);opacity:.5}to{transform:translate(-6%,8%) scale(1.08);opacity:1}}',
// ---- water-clear liquid glass (no colour of its own)
'.onx-dock,.onx-chips,.onx-sheet,.onx-cmt,ytm-pivot-bar-renderer,ytm-comments-entry-point-header-renderer{background:linear-gradient(135deg,rgba(255,255,255,.22) 0%,rgba(255,255,255,.05) 38%,rgba(255,255,255,.10) 100%),rgba(14,14,18,.30)!important;-webkit-backdrop-filter:blur(12px) saturate(1.8) brightness(1.08)!important;backdrop-filter:blur(12px) saturate(1.8) brightness(1.08)!important;border:1px solid rgba(255,255,255,.30)!important;box-shadow:0 18px 44px rgba(0,0,0,.5),inset 0 1.5px 0 rgba(255,255,255,.55),inset 3px 3px 6px -3px rgba(120,200,255,.45),inset -3px -3px 6px -3px rgba(255,150,110,.40),inset 0 -1.5px 0 rgba(255,255,255,.12),inset 1.5px 0 0 rgba(255,255,255,.16),inset -1.5px 0 0 rgba(255,255,255,.10)!important}',
'.onx-dock,.onx-chips,.onx-sheet,.onx-cmt,ytm-pivot-bar-renderer,ytm-comments-entry-point-header-renderer{--yt-spec-base-background:transparent!important;--yt-spec-menu-background:transparent!important;--yt-spec-general-background-a:transparent!important;--yt-spec-general-background-b:transparent!important;--yt-spec-general-background-c:transparent!important;--yt-spec-raised-background:rgba(255,255,255,.07)!important;--yt-spec-badge-chip-background:transparent!important}',
'.onx-sheet .onx-cmt,.onx-sheet ytm-comments-entry-point-header-renderer{background:none!important;-webkit-backdrop-filter:none!important;backdrop-filter:none!important;border:0!important;box-shadow:none!important}',
'.onx-clr{background:transparent!important;background-image:none!important}',
'.onx-free{height:auto!important;min-height:0!important;max-height:none!important;overflow:visible!important}',
// ---- floating bottom bar (home page) and floating Next bar (watch page)
'ytm-pivot-bar-renderer,.onx-float{position:fixed!important;left:50%!important;right:auto!important;width:calc((100vw - 28px)/.9)!important;margin:0 0 0 calc((100vw - 28px)/-1.8)!important;bottom:calc(6px + env(safe-area-inset-bottom,0px))!important;border-radius:34px!important;scale:.9;transform-origin:50% 100%}',
'.onx-float:not(ytm-pivot-bar-renderer){width:calc((100vw - 28px)/.78)!important;margin:0 0 0 calc((100vw - 28px)/-1.56)!important;scale:.78}',
'html.onx-kb ytm-pivot-bar-renderer,html.onx-kb .onx-float,html.onx-kb .onx-dock{opacity:0!important;visibility:hidden!important;pointer-events:none!important}',
'html.onx-so ytm-pivot-bar-renderer,html.onx-so .onx-float{opacity:0!important;visibility:hidden!important;pointer-events:none!important}',
'html.onx-down .onx-chips{opacity:0!important;visibility:hidden!important;pointer-events:none!important}',
'.onx-dock{border-radius:34px!important}',
'.onx-float,ytm-pivot-bar-renderer{will-change:transform;contain:layout style}',
'.onx-cmt,ytm-comments-entry-point-header-renderer{border-radius:24px!important}',
// ---- chips row (home page): every piece inside is a round pill, so no square corners or stray boxes
'.onx-chips{box-sizing:border-box!important;width:calc(100% - 24px)!important;margin:0 12px!important;height:auto!important;min-height:0!important;padding:4px 8px!important;border-radius:26px!important;align-items:center!important;box-shadow:inset 0 1.5px 0 rgba(255,255,255,.5),inset 0 -1.5px 0 rgba(255,255,255,.1)!important}',
'.onx-chips [class*="chip"],.onx-chips chip-shape{flex-shrink:0!important}',
'.onx-chips *{border-radius:999px!important}',
// ---- video cards
'.onx-card{box-sizing:border-box!important;width:calc(100% - 24px)!important;margin:10px 12px!important;border-radius:26px!important;overflow:hidden!important;background:linear-gradient(145deg,rgba(255,255,255,.14),rgba(255,255,255,.04) 45%,rgba(255,255,255,.08)),rgba(14,14,18,.28)!important;border:1px solid rgba(255,255,255,.24)!important;box-shadow:0 12px 30px rgba(0,0,0,.4),inset 0 1.5px 0 rgba(255,255,255,.35)!important;transition:transform .2s cubic-bezier(.2,.9,.3,1)}',
'.onx-card:active{transform:scale(.975)}',
'.onx-sheet .onx-card{background:none!important;border:0!important;box-shadow:none!important;margin:0!important;width:auto!important;border-radius:18px!important}',
// ---- sheets: settings, playlist (Mix), comments
'.onx-sheet{border-radius:32px 32px 30px 30px!important}',
'.onx-scrim{background:rgba(0,0,0,.30)!important}',
'.onx-sheet{-webkit-backdrop-filter:blur(24px) saturate(1.6)!important;backdrop-filter:blur(24px) saturate(1.6)!important;background:linear-gradient(135deg,rgba(255,255,255,.14) 0%,rgba(255,255,255,.03) 40%,rgba(255,255,255,.07) 100%),rgba(16,16,20,.62)!important}',
'ytm-mealbar-promo-renderer{display:none!important}',
// ---- smooth open animations (only a start frame, so YouTube\'s own movement is never fought)
'@media (prefers-reduced-motion:reduce){#onx-bg b{animation:none!important}}',
// while a video plays: the moving background stops (the glass blur stays)
'html.onx-vp #onx-bg b{animation:none!important;will-change:auto!important}',
// ---- press feedback
'ytm-pivot-bar-item-renderer,.onx-chips [class*="chip"],.onx-sheet button,.onx-sheet a,.onx-dock a,.onx-dock button{transition:transform .16s cubic-bezier(.3,1.5,.5,1)}',
'ytm-pivot-bar-item-renderer:active,.onx-chips [class*="chip"]:active,.onx-sheet button:active,.onx-sheet a:active,.onx-dock a:active,.onx-dock button:active{transform:scale(.93)}',
// ---- Subscribe pill, titles, badges
'ytm-subscribe-button-renderer button,.ytSubscribeButtonViewModelHost button,yt-subscribe-button-view-model button{background:#f2efe9!important;color:#0b0b0c!important;font-weight:650!important}',
'.slim-video-information-title{font-weight:650!important;letter-spacing:-.2px!important}',
'.media-item-headline{font-weight:600!important;letter-spacing:-.1px!important}',
'ytm-thumbnail-overlay-time-status-renderer{border-radius:999px!important;background:rgba(0,0,0,.62)!important}'
].join('\n');
function onxBg(){try{
var b=document.getElementById('onx-bg');if(b&&b.isConnected)return;
b=document.createElement('div');b.id='onx-bg';b.innerHTML='<b class="a"></b><b class="b"></b><b class="c"></b>';
(document.documentElement||document.body).appendChild(b)
}catch(e){}}
function onxCss(){try{
onxBg();
var s=document.getElementById('onx-css');
if(s&&s.isConnected&&s.textContent.length>200)return;
if(!s){s=document.createElement('style');s.id='onx-css'}
s.textContent=ONX_CSS;(document.documentElement||document.head).appendChild(s)
}catch(e){}}
onxCss();
// Quality: 4K for normal videos, 1440p for 60 fps videos, best available when that is missing; lowest (144p) while the app is in the background
var qBg=false,qVid='',qTry=0;
window.__onairBg=function(b){qBg=!!b;qTry=0};
function qPick(p){
var L=(p.getAvailableQualityLevels&&p.getAvailableQualityLevels())||[];
L=L.filter(function(x){return x!=='auto'});if(!L.length)return '';
var O=['highres','hd2160','hd1440','hd1080','hd720','large','medium','small','tiny'];
if(qBg)return L.indexOf('tiny')>-1?'tiny':L[L.length-1];
var f60=false;try{var r=p.getPlayerResponse&&p.getPlayerResponse();var F=(r&&r.streamingData&&r.streamingData.adaptiveFormats)||[];for(var i=0;i<F.length;i++){if(F[i].fps>=50&&F[i].height>=720){f60=true;break}}}catch(e){}
var cap=O.indexOf(f60?'hd1440':'hd2160');
for(var j=cap;j<O.length;j++)if(L.indexOf(O[j])>-1)return O[j];
return L[0];
}
setInterval(function(){try{
var p=document.getElementById('movie_player');if(!p||!p.getVideoData)return;
var id=(p.getVideoData()||{}).video_id||'';if(id!==qVid){qVid=id;qTry=0}
if(!id||qTry>12)return;
var q=qPick(p);if(!q)return;
if(p.getPlaybackQuality&&p.getPlaybackQuality()===q)return;
qTry++;
if(p.setPlaybackQualityRange)p.setPlaybackQualityRange(q,q);
if(p.setPlaybackQuality)p.setPlaybackQuality(q);
}catch(e){}},1000);
// Onair engine: finds cards, chips row, bottom bars and sheets by position and content. Nothing is remembered in the page itself,
// so when YouTube redraws something the look is put back at once (this is what made the old look disappear after a while).
var onxSeen=new WeakMap(),onxCardOf=new WeakMap(),onxSheetList=[],onxT=0,onxLast=0,onxBusy=false,onxScroll=0,onxSt=0;
function onxVid(a){return ((a.getAttribute('href')||'').match(/[?&]v=([^&]+)/)||[])[1]}
function onxAlpha(c){if(!c||c==='transparent')return 0;var m=/\/\s*([\d.]+%?)/.exec(c);if(m){var v=parseFloat(m[1]);return /%/.test(m[1])?v/100:v}var q=/rgba\(([^)]+)\)/.exec(c);if(q){var p=q[1].split(',');return p.length>3?(parseFloat(p[3])||0):1}return 1}
function onxClear(box,w){try{
var ds=box.querySelectorAll('*'),n=Math.min(ds.length,250);
for(var j=0;j<n;j++){var d=ds[j];if(d.classList.contains('onx-clr'))continue;
var t=d.tagName;if(t==='IMG'||t==='VIDEO'||t==='CANVAS'||t==='svg'||t==='path'||t==='SVG')continue;
var cs=getComputedStyle(d);if(onxAlpha(cs.backgroundColor)<.02&&cs.backgroundImage==='none')continue;
var q=d.getBoundingClientRect();if(q.width>=w*.6&&q.height>28)d.classList.add('onx-clr')}
}catch(x){}}
function onxCards(){try{
var as=document.querySelectorAll('a[href^="/watch"]'),n=Math.min(as.length,120),made=0;
for(var i=0;i<n;i++){var a=as[i];
var c0=onxCardOf.get(a);
if(c0){if(c0.isConnected){if(!c0.classList.contains('onx-card'))c0.classList.add('onx-card');continue}onxCardOf.delete(a)}
if(a.closest('.onx-sheet'))continue;
if(!a.querySelector('img,canvas,[class*="thumbnail"],[class*="Thumbnail"]'))continue;
var id=onxVid(a);if(!id)continue;
if(++made>10)break;
var c=a,e=a.parentElement;
while(e&&e!==document.body){
if(e.tagName==='YTM-APP'||e.tagName==='MAIN'||e.querySelector('video,#movie_player'))break;
if(e.getBoundingClientRect().height>700)break;
var ls=e.querySelectorAll('a[href^="/watch"]'),bad=false;
for(var k=0;k<ls.length;k++){var m=onxVid(ls[k]);if(m&&m!==id){bad=true;break}}
if(bad)break;c=e;e=e.parentElement}
if(c===a)continue;
var ex=c.closest('.onx-card');
if(ex){onxCardOf.set(a,ex);continue}
c.classList.add('onx-card');onxCardOf.set(a,c)
}
if(made>10)setTimeout(onxSoon,60);
}catch(x){}}
function onxChips(){try{
var SEL='ytm-chip-cloud-chip-renderer,chip-shape,[class*="chip-cloud-chip"],[class*="ChipShape"]';
var C=document.querySelectorAll(SEL);if(C.length<3)return;
if(C[0].closest('.onx-chips'))return;
var e=C[0].parentElement;
while(e&&e!==document.body&&e.querySelectorAll(SEL).length<3)e=e.parentElement;
if(!e||e===document.body)return;
var o=e,t=e;
while(t&&t!==document.body){var ov=getComputedStyle(t).overflowX;if((ov==='auto'||ov==='scroll')&&t.getBoundingClientRect().width<=innerWidth+2){o=t;break}t=t.parentElement}
o.classList.add('onx-chips');
var a=o.parentElement;
for(var k=0;k<5&&a&&a!==document.body&&a.tagName!=='YTM-APP';k++,a=a.parentElement){
if(onxAlpha(getComputedStyle(a).backgroundColor)>.02||getComputedStyle(a).backgroundImage!=='none')a.classList.add('onx-clr');
if(k<3&&a.getBoundingClientRect().height<120)a.classList.add('onx-free')}
}catch(x){}}
function onxBars(){try{
if(document.documentElement.classList.contains('onx-kb'))return;
var W=innerWidth,H=innerHeight,ys=[H-14,H-36,H-60,H-90];
for(var pi=0;pi<ys.length;pi++){
var L=document.elementsFromPoint(W/2,ys[pi]);
for(var i=0;i<L.length;i++){var e=L[i];
if(e===document.body||e===document.documentElement||e.tagName==='YTM-APP')continue;
if(e.closest('.onx-sheet')||e.closest('.onx-dock'))break;
var pv=e.closest('ytm-pivot-bar-renderer');
if(pv){var pa=pv.parentElement;for(var z=0;z<3&&pa&&pa!==document.body&&pa.tagName!=='YTM-APP';z++,pa=pa.parentElement){if(!pa.classList.contains('onx-clr')&&onxAlpha(getComputedStyle(pa).backgroundColor)>.02)pa.classList.add('onx-clr')}break}
var cs=getComputedStyle(e);if(cs.position!=='fixed'&&cs.position!=='sticky')continue;
var r=e.getBoundingClientRect();
if(r.width<W*0.8||r.height<40||r.height>170||r.top<H*0.6||r.bottom<H*0.8)continue;
if(e.querySelector('video,#movie_player'))continue;
var p=e.parentElement;
while(p&&p!==document.body&&p.tagName!=='YTM-APP'){var ps=getComputedStyle(p);if(ps.position!=='fixed'&&ps.position!=='sticky')break;var pr=p.getBoundingClientRect();if(pr.width<W*0.8||pr.height<40||pr.height>170)break;e=p;p=p.parentElement}
if(e.querySelector('ytm-pivot-bar-renderer')){if(!e.classList.contains('onx-clr'))e.classList.add('onx-clr');break}
var inn=e.querySelectorAll('.onx-dock,.onx-float');for(var k=0;k<inn.length;k++){inn[k].classList.remove('onx-dock');inn[k].classList.remove('onx-float')}
e.classList.add('onx-dock');
if(getComputedStyle(e).position==='fixed')e.classList.add('onx-float');
onxClear(e,e.getBoundingClientRect().width);break}}
}catch(x){}}
function onxComments(){try{
var W=innerWidth,H=innerHeight;
var K=document.querySelectorAll('ytm-comments-entry-point-header-renderer,[class*="omment"]');
for(var i=0;i<K.length&&i<80;i++){var s=K[i];
if(s.classList.contains('onx-cmt')||s.closest('.onx-sheet')||s.closest('.onx-cmt'))continue;
var r=s.getBoundingClientRect();
if(r.width<W*.8||r.width>W-6||r.height<50||r.height>420||r.bottom<0||r.top>H)continue;
if(s.querySelector('video,#movie_player'))continue;
if(onxAlpha(getComputedStyle(s).backgroundColor)<.05)continue;
var inn=s.querySelectorAll('.onx-cmt');for(var k=0;k<inn.length;k++)inn[k].classList.remove('onx-cmt');
s.classList.add('onx-cmt');onxClear(s,r.width)}
}catch(x){}}
function onxSheetOk(s,W,H){var r=s.getBoundingClientRect();return r.width>=W*.85&&r.height>=150&&r.height<=H*.93&&r.top>=H*.08&&r.bottom>=H*.78}
function onxMakeSheet(s){
if(s.classList.contains('onx-sheet')||s.classList.contains('onx-dock')||s.closest('.onx-sheet'))return;
var inn=s.querySelectorAll('.onx-sheet');for(var i=0;i<inn.length;i++)inn[i].classList.remove('onx-sheet');
s.classList.add('onx-sheet');if(onxSheetList.indexOf(s)<0)onxSheetList.push(s);onxClear(s,s.getBoundingClientRect().width)}
function onxPopups(){try{
var W=innerWidth,H=innerHeight;
// 1) sheets that carry a known name
var K=document.querySelectorAll('[role="dialog"],ytm-engagement-panel,ytm-bottom-sheet-renderer');
for(var i=0;i<K.length;i++){var s=K[i];
if(s.classList.contains('onx-sheet')){if(onxSheetList.indexOf(s)<0)onxSheetList.push(s);continue}
if(onxSheetOk(s,W,H)&&!s.querySelector('video,#movie_player'))onxMakeSheet(s)}
// 2) sheets found by where they are on the screen
var ys=[H*0.5,H*0.66,H*0.82];
for(var pi=0;pi<ys.length;pi++){
var L=document.elementsFromPoint(W/2,ys[pi]);
for(var j=0;j<L.length;j++){var q=L[j];
if(q===document.body||q===document.documentElement||q.tagName==='YTM-APP')continue;
if(q.classList.contains('onx-sheet')||q.classList.contains('onx-dock')||q.closest('.onx-sheet'))break;
if(getComputedStyle(q).position!=='fixed')continue;
if(!onxSheetOk(q,W,H)||q.querySelector('video,#movie_player'))continue;
var up=q.parentElement;
while(up&&up!==document.body&&up.tagName!=='YTM-APP'&&getComputedStyle(up).position==='fixed'&&onxSheetOk(up,W,H)&&!up.querySelector('video,#movie_player')){q=up;up=up.parentElement}
onxMakeSheet(q);
var Q=document.elementsFromPoint(W/2,H*0.12);
for(var k=0;k<Q.length;k++){var z=Q[k];
if(z===document.body||z===document.documentElement||z.tagName==='YTM-APP'||z.contains(q))continue;
var zs=getComputedStyle(z),zr=z.getBoundingClientRect();
if(zs.position==='fixed'&&zr.width>=W*.95&&zr.height>=H*.9&&!z.classList.contains('onx-scrim')){z.classList.add('onx-scrim');break}}
break}}
}catch(x){}}
// restarts the soft open animation every time a sheet comes on screen, and keeps its inside see-through
function onxTrack(){try{
var H=innerHeight,now=Date.now(),any=false;
for(var i=onxSheetList.length-1;i>=0;i--){var s=onxSheetList[i];
if(!s.isConnected){onxSheetList.splice(i,1);continue}
if(!s.classList.contains('onx-sheet'))s.classList.add('onx-sheet');
var r=s.getBoundingClientRect(),cs=getComputedStyle(s);
var vis=r.height>100&&r.top<H*.95&&r.bottom>H*.4&&cs.visibility!=='hidden'&&cs.display!=='none'&&parseFloat(cs.opacity)>.02;
var was=onxSeen.get(s)||0;
if(vis&&!was){onxSeen.set(s,1);swReset(s)}
else if(!vis&&was){onxSeen.set(s,0);swReset(s)}
if(vis){any=true;if(!s.__onxT||now-s.__onxT>250){s.__onxT=now;onxClear(s,r.width)}}}
window.__onxSheetVis=any;
document.documentElement.classList.toggle('onx-so',any);
onxPlock();
}catch(x){}}
function onxAll(){if(onxBusy||document.hidden)return;onxBusy=true;try{onxCss();onxCards();if(!onxScroll){onxBgFix();onxChips();onxBars();onxComments();onxPopups();onxTrack()}}catch(e){}finally{onxBusy=false}}
function onxRun(){onxLast=Date.now();onxAll()}
function onxSoon(){if(onxT)return;var d=Math.max(50,220-(Date.now()-onxLast));onxT=setTimeout(function(){onxT=0;if(window.requestIdleCallback)requestIdleCallback(onxRun,{timeout:120});else onxRun()},d)}
var onxFastT=0;
function onxFast(){try{var now=Date.now();if(now-onxFastT<40)return;onxFastT=now;
var W=innerWidth,H=innerHeight,K=document.querySelectorAll('[role="dialog"],ytm-engagement-panel,ytm-bottom-sheet-renderer');
for(var i=0;i<K.length;i++){var s=K[i];if(s.classList.contains('onx-sheet'))continue;if(onxSheetOk(s,W,H)&&!s.querySelector('video,#movie_player'))onxMakeSheet(s)}}catch(e){}}
try{new MutationObserver(function(rs){var n=Math.min(rs.length,40);for(var i=0;i<n;i++){var t=rs[i].target;if(!t||t.nodeType!==1||!t.closest||!t.closest('#movie_player,.html5-video-player')){if(!onxScroll)onxFast();onxSoon();return}}}).observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:['class','hidden','aria-hidden']})}catch(e){}
['yt-navigate-finish','yt-page-data-updated','pageshow','visibilitychange','resize','orientationchange','transitionend','touchend'].forEach(function(ev){try{window.addEventListener(ev,onxSoon,true)}catch(e){}});
try{window.addEventListener('scroll',function(){onxScroll=1;clearTimeout(onxSt);onxSt=setTimeout(function(){onxScroll=0;onxSoon()},160)},{passive:true,capture:true})}catch(e){}
// ---- keyboard: bottom bars hide while the keyboard is open (they used to jump up above it)
var kbW=innerWidth,kbH=innerHeight;
function kbChk(){try{if(innerWidth!==kbW){kbW=innerWidth;kbH=innerHeight}else if(innerHeight>kbH)kbH=innerHeight;document.documentElement.classList.toggle('onx-kb',innerHeight<kbH-140)}catch(e){}}
window.addEventListener('resize',kbChk);kbChk();
// ---- the top row (chips) goes away completely when scrolling down and comes back when scrolling up
var lastSy=0;
window.addEventListener('scroll',function(e){try{var t=e.target;if(t!==document&&t!==document.documentElement&&t!==document.body)return;var y=window.scrollY||0,d=y-lastSy;lastSy=y;var c=document.documentElement.classList;if(y<60)c.remove('onx-down');else if(d>6)c.add('onx-down');else if(d<-6)c.remove('onx-down')}catch(x){}},{passive:true,capture:true});
// ---- pull-down must never refresh the page while a sheet is open, or on a video / Shorts page
var plS=-1,plHold=false;
function onxPlock(){try{if(plHold)return;var want=(window.__onxSheetVis||/^\/(watch|shorts)/.test(location.pathname))?1:0;if(want===plS)return;plS=want;if(window.OnairBr&&OnairBr.pullLock)OnairBr.pullLock(!!want)}catch(e){}}
setInterval(onxPlock,500);
// ---- every video that is opened (watch page or Shorts) starts with sound on; only once per video, so a mute by hand stays muted
var umKey='',umTry=0;
setInterval(function(){try{
var path=location.pathname;if(path.indexOf('/watch')!==0&&path.indexOf('/shorts')!==0)return;
var key=path+location.search;if(key!==umKey){umKey=key;umTry=0}
if(umTry>=12)return;
var pl=document.querySelector('.html5-video-player');
if(pl&&(pl.classList.contains('ad-showing')||pl.classList.contains('ad-interrupting')))return;
var v=document.querySelector('video.html5-main-video,video');if(!v)return;
if(!v.muted&&v.volume>0){umTry=99;return}
umTry++;
var p=document.getElementById('movie_player');
try{if(p&&p.unMute)p.unMute()}catch(e){}
try{if(p&&p.getVolume&&p.getVolume()===0&&p.setVolume)p.setVolume(100)}catch(e){}
v.muted=false;if(v.volume===0)v.volume=1;
}catch(e){}},500);
// ---- swipe down on a sheet (description, comments, playlist, menu) closes it, like the YouTube app
var swS=null,swX=0,swY=0,swT0=0,swTop=false,swOn=false,swDy=0;
function swReset(s){try{if(!s||!s.__swDirty)return;s.__swDirty=false;s.style.removeProperty('transition');s.style.removeProperty('transform');if(s.__swT)s.style.transform=s.__swT;if(s.__swTr)s.style.transition=s.__swTr}catch(e){}}
function swAtTop(t,s){var e=t;while(e&&e!==document.body&&e!==document.documentElement){if(e.scrollHeight>e.clientHeight+2){var o=getComputedStyle(e).overflowY;if((o==='auto'||o==='scroll')&&e.scrollTop>1)return false}if(e===s)break;e=e.parentElement}return true}
function swClose(s){try{
var b=s.querySelector('button[aria-label*="lose"],[role="button"][aria-label*="lose"]');
if(b){b.click();return true}
var sc=document.querySelector('.onx-scrim');if(sc){sc.click();return true}
var r=s.getBoundingClientRect(),el=document.elementFromPoint(innerWidth/2,Math.max(4,r.top/2));
if(el&&!s.contains(el)){el.click();return true}
}catch(e){}return false}
document.addEventListener('touchstart',function(e){try{
swOn=false;swS=null;
var t=e.target;if(!t||!t.closest)return;
if(t.closest('.onx-sheet,[role="dialog"],ytm-engagement-panel,ytm-bottom-sheet-renderer')){plHold=true;plS=1;if(window.OnairBr&&OnairBr.pullLock)OnairBr.pullLock(true)}
var s=t.closest('.onx-sheet');
if(!s||!e.touches||e.touches.length!==1)return;
swS=s;swX=e.touches[0].clientX;swY=e.touches[0].clientY;swT0=Date.now();swTop=swAtTop(t,s);swDy=0
}catch(x){}},{passive:true,capture:true});
document.addEventListener('touchmove',function(e){try{
if(!swS||!e.touches||e.touches.length!==1)return;
var dy=e.touches[0].clientY-swY,dx=e.touches[0].clientX-swX;
if(!swOn){
if(dy<-10||(Math.abs(dx)>24&&Math.abs(dx)>dy)){swS=null;return}
if(swTop&&dy>14&&dy>Math.abs(dx)*1.4){swOn=true;if(!swS.__swDirty){swS.__swDirty=true;swS.__swT=swS.style.getPropertyValue('transform');swS.__swTr=swS.style.getPropertyValue('transition')}}
}
if(swOn){swDy=Math.max(0,dy);swS.style.setProperty('transition','none','important');swS.style.setProperty('transform','translate3d(0,'+swDy+'px,0)','important')}
}catch(x){}},{passive:true,capture:true});
function swEnd(){try{
var s=swS,dy=swDy,on=swOn;
plHold=false;plS=-1;onxPlock();
swS=null;swOn=false;
if(!s||!on)return;
var v=dy/Math.max(1,Date.now()-swT0),ok=false;
if(dy>110||(dy>45&&v>.5))ok=swClose(s);
if(ok){s.style.setProperty('transition','transform .2s ease-out','important');s.style.setProperty('transform','translate3d(0,'+Math.max(dy,innerHeight*.6)+'px,0)','important');setTimeout(function(){swReset(s)},450)}
else{s.style.setProperty('transition','transform .2s ease-out','important');s.style.setProperty('transform','translate3d(0,0,0)','important');setTimeout(function(){swReset(s)},240)}
}catch(x){}}
document.addEventListener('touchend',swEnd,{passive:true,capture:true});
document.addEventListener('touchcancel',swEnd,{passive:true,capture:true});
// ---- gestures on the video (watch page): hold a finger = 2x speed while held, two fingers = zoom to fill the screen
var gsOld=1,gsOn=false,gsT=null,gsX=0,gsY=0,gsBadge=null,gsPin=false,gsD0=1,gsS0=1,gsS=1,gsKey='';
function gsVid(){return document.querySelector('video.html5-main-video,video')}
function gsDist(e){var a=e.touches[0],b=e.touches[1],dx=a.clientX-b.clientX,dy=a.clientY-b.clientY;return Math.max(1,Math.sqrt(dx*dx+dy*dy))}
function gsShow(t,pl){try{
if(!gsBadge||gsBadge.parentNode!==pl){gsBadge=document.createElement('div');gsBadge.style.cssText='position:absolute;left:50%;top:12px;transform:translateX(-50%);z-index:60;padding:6px 14px;border-radius:999px;background:rgba(20,20,24,.72);color:#fff;font:600 13px/1 sans-serif;pointer-events:none;border:1px solid rgba(255,255,255,.3)';pl.appendChild(gsBadge)}
gsBadge.textContent=t;gsBadge.style.display=t?'block':'none'}catch(e){}}
function gsApply(v,sc,anim){try{if(!v)return;
if(v.__onxT0===undefined)v.__onxT0=v.style.getPropertyValue('transform');
v.style.setProperty('transition',anim?'transform .2s ease-out':'none','important');
if(sc<=1.001){v.style.removeProperty('transform');if(v.__onxT0)v.style.transform=v.__onxT0}
else v.style.setProperty('transform','scale('+sc+')','important');
gsS=sc}catch(e){}}
function gsSnap(v,pl){
if(gsS<1.12){gsApply(v,1,true);return}
var vw=v.offsetWidth||1,vh=v.offsetHeight||1,fill=Math.max(pl.clientWidth/vw,pl.clientHeight/vh);
gsApply(v,fill>1.03?fill:Math.min(gsS,2),true)}
function gsAttach(pl){
if(pl.__onxG)return;pl.__onxG=1;
pl.addEventListener('contextmenu',function(e){if(gsOn||gsT)e.preventDefault()});
pl.addEventListener('touchstart',function(e){try{
if(location.pathname.indexOf('/watch')!==0)return;
if(e.touches.length===2){clearTimeout(gsT);gsT=null;gsPin=true;gsD0=gsDist(e);gsS0=gsS;if(e.cancelable)e.preventDefault();return}
if(e.touches.length!==1)return;
var t=e.target;if(t&&t.closest&&t.closest('.ytp-chrome-bottom,.ytp-chrome-top,.ytp-settings-menu,button,a,.ytp-progress-bar-container'))return;
gsX=e.touches[0].clientX;gsY=e.touches[0].clientY;
clearTimeout(gsT);
gsT=setTimeout(function(){gsT=null;var v=gsVid();if(!v||v.paused)return;
if(pl.classList.contains('ad-showing')||pl.classList.contains('ad-interrupting'))return;
gsOld=v.playbackRate||1;v.playbackRate=2;gsOn=true;gsShow('2x',pl);try{if(navigator.vibrate)navigator.vibrate(12)}catch(x){}},450)
}catch(x){}},{passive:false});
pl.addEventListener('touchmove',function(e){try{
if(gsPin&&e.touches.length===2){if(e.cancelable)e.preventDefault();gsApply(gsVid(),Math.max(1,Math.min(3,gsS0*gsDist(e)/gsD0)),false);return}
if(gsT&&e.touches.length===1){var dx=e.touches[0].clientX-gsX,dy=e.touches[0].clientY-gsY;if(dx*dx+dy*dy>144){clearTimeout(gsT);gsT=null}}
}catch(x){}},{passive:false});
function gsEnd(e){try{
clearTimeout(gsT);gsT=null;
if(gsOn){gsOn=false;var v=gsVid();if(v)v.playbackRate=gsOld||1;gsShow('',pl)}
if(gsPin&&(!e.touches||e.touches.length<2)){gsPin=false;var v2=gsVid();if(v2)gsSnap(v2,pl)}
}catch(x){}}
pl.addEventListener('touchend',gsEnd,{passive:true});
pl.addEventListener('touchcancel',gsEnd,{passive:true})}
setInterval(function(){try{
var key=location.pathname+location.search;
if(key!==gsKey){gsKey=key;if(gsS>1)gsApply(gsVid(),1,false)}
if(location.pathname.indexOf('/watch')!==0)return;
var pl=document.getElementById('movie_player');if(pl)gsAttach(pl)
}catch(e){}},700);
// ---- red moving background: pages whose own boxes paint a solid colour over it are made see-through
var bgT=0;
function onxBgFix(){try{
var now=Date.now();if(now-bgT<700)return;bgT=now;
if(document.fullscreenElement||location.pathname.indexOf('/shorts')===0)return;
var W=innerWidth,H=innerHeight,P=[[W/2,H*.3],[W/2,H*.55],[W/2,H*.8],[6,H*.5],[W-6,H*.5]];
for(var pi=0;pi<P.length;pi++){var L=document.elementsFromPoint(P[pi][0],P[pi][1]);
for(var i=0;i<L.length;i++){var e=L[i],t=e.tagName;
if(e.id==='onx-bg'||e===document.documentElement||t==='VIDEO'||t==='IMG'||t==='CANVAS'||t==='svg')continue;
if(e.classList.contains('onx-clr')||e.classList.contains('onx-scrim'))continue;
if(e.closest('#movie_player,.html5-video-player,.onx-sheet,.onx-card,.onx-dock,.onx-chips,.onx-cmt'))continue;
var r=e.getBoundingClientRect();if(r.width<W*.95||r.height<H*.4)continue;
var cs=getComputedStyle(e);if(cs.position==='fixed')continue;
if(onxAlpha(cs.backgroundColor)>.02||cs.backgroundImage!=='none')e.classList.add('onx-clr')}}
}catch(x){}}
var onxVp=false;
function onxVpChk(){try{var on=false,pa=location.pathname;
if(pa.indexOf('/watch')===0||pa.indexOf('/shorts')===0){var v=document.querySelector('video.html5-main-video,video');on=!!(v&&!v.paused&&!v.ended)}
if(on!==onxVp){onxVp=on;document.documentElement.classList.toggle('onx-vp',on)}}catch(e){}}
setInterval(onxVpChk,700);
['playing','pause','ended'].forEach(function(n){document.addEventListener(n,onxVpChk,true)});
setInterval(function(){if(!onxScroll&&!onxVp)onxAll()},2000);
onxAll();
// Closes the empty black space between the video and its title (watch page, only at the top of the page)
function gapFix(){try{
if(onxScroll||document.hidden)return;
if(location.pathname.indexOf('/watch')!==0||window.scrollY>4)return;
var v=document.querySelector('video.html5-main-video,video');if(!v)return;
var vb=v.getBoundingClientRect().bottom;if(!(vb>0))return;
var t=document.querySelector('.slim-video-information-title,ytm-slim-video-information-renderer h2,h1.slim-video-information-title');if(!t)return;
var e=t,best=null;
while(e&&e!==document.body){if(e.getBoundingClientRect().top>=vb-2)best=e;else break;e=e.parentElement}
if(!best)return;
var gap=best.getBoundingClientRect().top-vb;
if(gap>16&&gap<600){var cur=parseFloat(best.getAttribute('data-onair-gap')||'0');cur=cur-(gap-10);best.setAttribute('data-onair-gap',String(cur));best.style.setProperty('margin-top',cur+'px','important')}
}catch(e){}}
setInterval(gapFix,500);
})();
"""

// Hanime (Play Now only): the pre-roll ad runs ~21 s (Skip after ~5 s) and after it the player sits at 0:00 until it is tapped again.
// The script clicks Skip as soon as it appears and restarts the biggest video when it is stuck at 0:00, so the stream address is sniffed sooner.
// It only runs when Play Now is on (evaluated from onPageFinished for hanime.tv), never while browsing by hand.
private val HANIME_JS = """
(function(){
if(window.__oaHanime)return;window.__oaHanime=1;
if(!/hanime\.tv$/i.test(location.hostname))return;
var n=0,kicked=false;
var t=setInterval(function(){
n++;
try{
var els=document.querySelectorAll('button,[role=button],a,div[class*=skip],div[class*=Skip]');
for(var i=0;i<els.length;i++){
var e=els[i],tx=(e.textContent||'').trim();
if(!/^(skip ad|skip)$/i.test(tx))continue;
var r=e.getBoundingClientRect();
if(r.width<4||r.height<4)continue;
var cs=null;try{cs=getComputedStyle(e)}catch(x){}
if(cs&&(cs.display==='none'||cs.visibility==='hidden'))continue;
e.click();
try{OnairStep.note('hanime: skipped ad')}catch(x){}
break;
}
if(!kicked){
var vs=document.querySelectorAll('video'),bv=null,ba=0;
for(var j=0;j<vs.length;j++){
var vv=vs[j],rr=vv.getBoundingClientRect(),aa=rr.width*rr.height;
if(aa>ba){ba=aa;bv=vv}
}
if(bv&&bv.paused&&bv.currentTime<1&&isFinite(bv.duration)&&bv.duration>5&&bv.readyState>1){
var p=bv.play();if(p&&p.catch)p.catch(function(){});
kicked=true;
try{OnairStep.note('hanime: restarted video at 0:00')}catch(x){}
}
}
}catch(e){}
if(n>240){clearInterval(t)}
},500);
})();
"""
// No coloured flash when a button or box is tapped (all websites)
private val TAP_JS = """
(function(){
if(window.__onairTap)return;window.__onairTap=1;
try{var s=document.createElement('style');s.textContent='*,*::before,*::after{-webkit-tap-highlight-color:rgba(0,0,0,0)!important}html{--yt-spec-touch-response:rgba(0,0,0,0)!important;--yt-spec-touch-response-inverse:rgba(0,0,0,0)!important}yt-touch-feedback-shape,.yt-spec-touch-feedback-shape{display:none!important}';(document.head||document.documentElement).appendChild(s)}catch(e){}
})();
"""

// Click-under / popunder overlay guard (Block ads): a transparent or empty cross-site anchor
// stretched over most of the screen is never the link the person meant to tap (the button or
// player under it is). Kill that one click and remove the overlay, so the next tap reaches the
// real page. Visible links (text/image, normal size) are never touched, same-site never touched.
private val AD_GUARD_JS = """
(function(){
if(window.__onairAdGuard)return;window.__onairAdGuard=1;
function on(){try{return !!(window.OnairStep&&OnairStep.ads())}catch(e){return false}}
function site(h){var p=String(h||'').toLowerCase().split('.');if(p.length<=2)return p.join('.');var t=p[p.length-2];return (p[p.length-1].length==2&&/^(co|com|org|net|gov|ac)$/.test(t))?p.slice(-3).join('.'):p.slice(-2).join('.')}
function bgImg(el){
 try{
  var cs=getComputedStyle(el);
  if(cs.backgroundImage&&cs.backgroundImage!='none')return true;
  var kids=el.querySelectorAll('*');
  for(var i=0;i<kids.length&&i<40;i++){var k=getComputedStyle(kids[i]);if(k.backgroundImage&&k.backgroundImage!='none')return true}
 }catch(e){}
 return false;
}
function overlay(a){
 try{
  var r=a.getBoundingClientRect(),vw=window.innerWidth||0,vh=window.innerHeight||0;
  if(!vw||!vh||r.width<vw*0.6||r.height<vh*0.35)return false;
  var cs=getComputedStyle(a),op=parseFloat(cs.opacity||'1');
  var txt=((a.innerText||a.textContent||'')+' '+(a.getAttribute('aria-label')||'')+' '+(a.getAttribute('title')||'')).trim();
  var media=a.querySelector('img,video,canvas,svg,picture');
  var bg=cs.backgroundColor||'';
  var clearBg=(bg=='transparent'||/rgba\([^)]*,\s*0(?:\.0+)?\)/.test(bg));
  var invisible=op<0.08||cs.visibility=='hidden'||(clearBg&&!bgImg(a)&&!media&&txt.length<3);
  return invisible;
 }catch(e){return false}
}
function visible(el){
 try{
  var r=el.getBoundingClientRect(),cs=getComputedStyle(el);
  return r.width>4&&r.height>4&&parseFloat(cs.opacity||'1')>=0.08&&cs.visibility!='hidden'&&cs.display!='none';
 }catch(e){return false}
}
function intent(u,k,label){
 try{if(window.OnairStep&&OnairStep.intent)OnairStep.intent(String(u||''),k,String(label||'').slice(0,80),'__ONAIR_INTENT_TOKEN__')}catch(e){}
}
document.addEventListener('click',function(e){
 try{
  if(!e.isTrusted)return;
  var a=e.target&&e.target.closest?e.target.closest('a[href]'):null;
  if(a){
   var u;try{u=new URL(a.href,location.href)}catch(x){return}
   if((u.protocol=='http:'||u.protocol=='https:')&&site(u.hostname)!=site(location.hostname)&&on()&&overlay(a)){
    e.preventDefault();e.stopPropagation();e.stopImmediatePropagation();
    try{a.remove()}catch(x){a.style.display='none'}
    return;
   }
   if(visible(a))intent(u.href,'link',(a.innerText||a.textContent||a.getAttribute('aria-label')||'').trim());
   return;
  }
  var b=e.target&&e.target.closest?e.target.closest('button,input[type=submit],input[type=button],[role=button]'):null;
  if(b&&visible(b)){
   var f=b.form||(b.closest?b.closest('form'):null);
   var act='';try{if(f&&f.action)act=new URL(f.action,location.href).href}catch(x){}
   intent(act,f?'form':'button',(b.innerText||b.value||b.getAttribute('aria-label')||'').trim());
  }
 }catch(x){}
},true);
document.addEventListener('submit',function(e){
 try{
  if(!e.isTrusted)return;
  var f=e.target;if(!f||!f.action)return;
  intent(new URL(f.action,location.href).href,'form','');
 }catch(x){}
},true);
})();
"""

// "AdBlocker detected" popup killer (all websites, Ruposh 2026-12-27:
// Mitaku CHP ADBLOCK modal blocked the page). Detector scripts are
// stopped in shouldInterceptRequest; this is the second net for
// inline/unknown detectors: any overlay/dialog whose own text says
// adblock detected / disable your ad blocker / CHP Adblock is
// removed as soon as it appears (MutationObserver, document-start),
// its backdrop is cleared and page scroll/blur is restored. Removal
// is synchronous inside the MutationObserver callback (a microtask,
// so it lands before the next paint) plus a document-start CSS
// pre-hide for detector-named containers: Ruposh 2026-12-27 saw the
// popup blink on every page-to-page navigation because the old scan
// was throttled 60-800ms behind the insertion. A normal
// article mentioning adblockers is never touched: removal needs an
// overlay/dialog shape (fixed/absolute/sticky, dialog role, or a
// high-z cover) or a detector-named id/class, and short popup text.
private val ADB_POPUP_JS = """
(function(){
if(window.__onairAdbPopup)return;window.__onairAdbPopup=1;
try{
 var st=document.createElement('style');st.id='onair-adb-hide';
 st.textContent='.chp_branding,[class^="chp_ads_block"],[id^="chp_ads_block"],body>[class*="adblock-detector" i],body>[id*="adblock-detector" i],body>[class*="adblock-modal" i],body>[id*="adblock-modal" i],body>[class*="adblock-popup" i],body>[id*="adblock-popup" i],body>[class*="anti-adblock" i],body>[id*="anti-adblock" i]{display:none!important;visibility:hidden!important}';
 (document.head||document.documentElement).appendChild(st);
}catch(e){}
var RE=/(ads?\s*-?\s*block(?:er)?\s+(?:detected|detector|is\s+(?:enabled|active|on))|disable\s+(?:your\s+)?(?:ad\s*-?\s*block|ads?\s+blocker)|turn\s+off\s+(?:your\s+)?(?:ad\s*-?\s*block|ads?\s+blocker)|we\s+(?:have\s+)?detected[^.]{0,60}ad\s*-?\s*block|detected\s+that\s+you\s+are\s+using[^.]{0,60}block|chp\s*adblock|powered\s+by[^.]{0,30}adblock|whitelist\s+(?:us|this\s+site|our\s+site)[^.]{0,80}ad|allow\s+ads\s+(?:on|for)\s+this\s+site|please\s+support\s+us\s+by\s+disabling)/i;
function txt(el){return String(el.textContent||'').replace(/\s+/g,' ').trim()}
function named(el){
 var s=String((el.id||'')+' '+(typeof el.className=='string'?el.className:'')).toLowerCase();
 return /chp[-_ ]?ad|adblock|ad-block|ads-block|anti-ad|adb[-_ ]?(detector|modal|popup|notice)/.test(s);
}
function overlayish(el){
 try{
  var cs=getComputedStyle(el),r=el.getBoundingClientRect();
  var vw=window.innerWidth||0,vh=window.innerHeight||0;
  if(cs.display=='none'||cs.visibility=='hidden')return false;
  var role=(el.getAttribute&&el.getAttribute('role'))||'';
  if(role=='dialog'||role=='alertdialog')return true;
  var pos=cs.position;
  if(pos=='fixed'||pos=='absolute'||pos=='sticky')return r.width>vw*0.25&&r.height>30;
  var z=parseInt(cs.zIndex,10);
  return !isNaN(z)&&z>=999&&r.width>vw*0.4&&r.height>vh*0.2;
 }catch(e){return false}
}
function kill(el){
 var cur=el,best=null;
 for(var i=0;i<8&&cur&&cur!==document.body&&cur!==document.documentElement;i++){
  var t=txt(cur);
  if(t.length>3000)break;
  if(RE.test(t)&&(overlayish(cur)||named(cur)))best=cur;
  cur=cur.parentElement;
 }
 if(!best)return false;
 try{best.remove()}catch(e){try{best.style.display='none'}catch(x){}}
 return true;
}
function unlock(){
 try{
  [document.documentElement,document.body].forEach(function(el){
   if(!el||!el.style)return;
   if(el.style.overflow=='hidden')el.style.overflow='';
   if(el.style.overflowY=='hidden')el.style.overflowY='';
  });
  var b=document.querySelectorAll('[style*="blur"]');
  for(var i=0;i<b.length;i++){if(/blur/.test(b[i].style.filter||''))b[i].style.filter=''}
 }catch(e){}
}
var lastScan=0,scanning=false,lastRemoved=0;
function scan(){
 if(scanning)return;
 scanning=true;
 try{
  if(!document.body){scanning=false;return}
  lastScan=Date.now();
  if(!RE.test(String(document.body.textContent||''))){scanning=false;return}
  var els=document.querySelectorAll('div,section,aside,dialog,[role="dialog"],[role="alertdialog"]');
  var cands=[];
  for(var i=0;i<els.length;i++){
   var t=txt(els[i]);
   if(t.length>=8&&t.length<=3000&&RE.test(t))cands.push([t.length,els[i]]);
  }
  cands.sort(function(a,b){return a[0]-b[0]});
  var removed=false;
  for(var j=0;j<cands.length;j++){
   var el=cands[j][1];
   if(el.isConnected===false)continue;
   if(kill(el))removed=true;
  }
  if(removed){
   var all=document.querySelectorAll('div,section,aside');
   for(var k=0;k<all.length;k++){
    var e=all[k];
    var s=String((e.id||'')+' '+(typeof e.className=='string'?e.className:'')).toLowerCase();
    if(/backdrop|overlay|modal|popup|chp|adblock/.test(s)&&txt(e).length<8&&overlayish(e)&&!e.querySelector('video,img,iframe,a,button,input')){
     try{e.remove()}catch(x){}
    }
   }
   unlock();
   lastRemoved=Date.now();
   setTimeout(scan,60);
   setTimeout(scan,400);
  }
 }catch(e){}
 scanning=false;
}
function hot(el,isAttr){
 try{
  if(!el||el.nodeType!==1)return false;
  if(named(el))return true;
  if(isAttr){
   if(el===document.body||el===document.documentElement)return false;
   if(!overlayish(el))return false;
  }
  var raw=String(el.textContent||'');
  if(raw.length>=8&&raw.length<=6000&&RE.test(raw))return true;
  if(el.querySelector&&el.querySelector('[class*="adblock" i],[id*="adblock" i],[class*="chp_ads_block"],[id*="chp_ads_block"]'))return true;
  if(Date.now()-lastRemoved<2500&&raw.length<8&&overlayish(el))return true;
 }catch(e){}
 return false;
}
try{new MutationObserver(function(muts){
 for(var i=0;i<muts.length;i++){
  var mu=muts[i];
  if(mu.type=='attributes'){if(hot(mu.target,true)){scan();return}continue}
  var added=mu.addedNodes||[];
  for(var j=0;j<added.length;j++){
   var n=added[j];
   if(n&&n.nodeType==3)n=n.parentElement;
   if(hot(n,false)){scan();return}
  }
 }
}).observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:['class','style','hidden']})}catch(e){}
document.addEventListener('DOMContentLoaded',scan);
[0,400,1200,3000,6000].forEach(function(d){setTimeout(scan,d)});
})();
"""

// Well-known ad and tracking servers. Only used when "Block ads" is on. It is a basic list, not every ad is caught.
// Pages run under the floating glass bars. These empty spacers (not shown on the home page) let the page start below the top bar and end above the bottom bar.
private val PAD_JS = """
(function(){
if(window.top!==window||location.host==="onair.start")return;
function a(){if(document.getElementById("onair-pad"))return;var s=document.createElement("style");s.id="onair-pad";s.textContent="html::before{content:'';display:block;height:"+(location.host==="onair.search"?50:56)+"px}html::after{content:'';display:block;height:12px}";(document.head||document.documentElement).appendChild(s)}
a();document.addEventListener("DOMContentLoaded",a);
})();
"""

// The Onair wordmark, the same one the main app shows at the top left of its home page.
private val BRAND_SVG = """<svg viewBox="0 0 716.7 130.1" role="img" aria-label="BrowsOn"><style>.bwa,.bwb,.bwc{will-change:transform,opacity}.bwa{transform:translateX(-480.9px);animation:bwA 9s infinite}.bwb{opacity:0;animation:bwB 9s infinite}.bwc{opacity:1;animation:bwC 9s infinite}@keyframes bwA{0%,36.7%{transform:translateX(-480.9px);animation-timing-function:cubic-bezier(.65,0,.35,1)}50%,86.7%{transform:translateX(0);animation-timing-function:cubic-bezier(.65,0,.35,1)}100%{transform:translateX(-480.9px)}}@keyframes bwB{0%,36.7%{opacity:0}47%,86.7%{opacity:1}97%,100%{opacity:0}}@keyframes bwC{0%,36.7%{opacity:1}44%,86.7%{opacity:0}100%{opacity:1}}@media (prefers-reduced-motion:reduce){.bwa,.bwb,.bwc{animation:none}}</style><g class="bwa"><path class="bwb" fill-rule="evenodd" d="M253.7 37.2 254.1 37.6 254.1 38.7 254.5 39.0 254.8 40.9 255.6 42.0 255.6 42.7 255.9 43.1 255.9 43.8 256.3 44.2 256.3 44.9 256.7 45.3 256.7 46.0 257.0 46.4 257.0 47.1 257.4 47.5 257.4 48.2 257.8 48.6 257.8 49.3 258.1 49.7 258.1 50.4 258.5 50.8 258.5 51.5 258.9 51.9 258.9 52.6 259.2 53.0 259.2 53.7 259.6 54.1 259.6 54.8 260.0 55.2 260.0 55.9 260.3 56.3 260.3 57.0 260.7 57.4 260.7 58.1 261.1 58.5 261.1 59.2 261.4 59.6 261.4 60.3 261.8 60.7 261.8 61.4 262.2 61.8 262.2 62.5 262.5 62.9 262.5 63.6 262.9 64.0 262.9 64.7 263.3 65.1 263.3 65.8 263.6 66.2 263.6 66.9 264.0 67.3 264.0 68.0 264.4 68.4 264.4 69.1 264.8 69.5 264.8 70.3 265.1 70.6 265.1 71.4 265.5 71.7 265.5 72.5 265.9 72.8 265.9 73.6 266.2 73.9 266.2 74.7 266.6 75.0 266.6 75.8 267.0 76.1 267.0 76.9 267.3 77.2 267.3 78.0 267.7 78.3 268.4 81.3 269.2 82.4 269.2 83.5 269.9 84.6 269.9 85.3 270.3 85.7 270.3 86.4 270.6 86.8 270.6 87.5 271.0 87.9 271.0 88.6 271.4 89.0 271.4 89.7 271.7 90.1 271.7 90.8 272.1 91.2 272.1 91.9 272.5 92.3 272.5 93.0 272.8 93.4 272.8 94.1 273.2 94.5 273.9 97.4 274.7 98.5 274.7 99.3 275.0 99.6 275.0 100.4 275.4 100.7 275.4 101.5 275.8 101.8 275.8 102.6 276.1 102.9 276.1 103.7 276.5 104.0 276.5 104.8 276.9 105.1 276.9 105.9 277.2 106.2 277.2 107.0 277.6 107.3 277.6 108.1 278.0 108.4 278.0 109.2 278.3 109.5 278.3 110.3 278.7 110.6 279.4 113.6 280.2 114.7 280.2 115.4 280.5 115.8 280.5 116.5 280.9 116.9 280.9 117.6 281.3 118.0 281.3 118.7 281.6 119.1 281.6 119.8 282.0 120.2 282.0 120.9 282.4 121.3 282.4 122.0 282.7 122.4 282.7 123.1 283.1 123.5 283.8 126.4 310.3 126.4 310.7 126.1 310.7 125.3 311.4 124.2 311.8 122.4 312.5 121.3 312.5 120.6 312.9 120.2 313.6 117.3 314.3 116.2 314.7 114.3 315.4 113.2 315.8 111.4 316.5 110.3 317.3 107.3 318.0 106.2 318.4 104.4 319.1 103.3 319.5 101.5 320.2 100.4 320.9 97.4 321.7 96.3 321.7 95.6 323.1 92.7 323.5 90.8 324.2 89.7 324.6 87.9 325.3 86.8 325.3 86.0 326.4 83.8 326.4 83.1 327.5 80.9 327.5 80.2 328.3 79.4 329.7 82.4 329.7 83.1 330.8 85.3 331.6 88.2 332.3 89.3 332.3 90.1 333.1 91.2 333.1 91.9 334.2 94.1 334.5 96.0 335.3 97.1 335.6 98.9 336.4 100.0 337.1 102.9 337.8 104.0 337.8 104.8 338.9 107.0 339.7 109.9 340.4 111.0 341.1 113.9 341.9 115.0 342.2 116.9 343.0 118.0 343.0 118.7 343.3 119.1 344.1 122.0 344.8 123.1 345.5 126.1 345.9 126.4 372.3 126.4 372.7 125.0 373.1 124.6 373.1 123.9 373.4 123.5 373.4 122.8 374.2 121.7 374.2 120.9 374.5 120.6 374.5 119.8 375.3 118.4 375.3 117.3 376.4 115.0 376.4 114.3 376.7 113.9 376.7 113.2 377.1 112.8 377.1 112.1 377.5 111.7 377.5 111.0 377.8 110.6 378.6 107.7 379.3 106.6 379.3 105.9 379.7 105.5 379.7 104.8 380.1 104.4 380.1 103.7 380.4 103.3 380.4 102.6 380.8 102.2 381.5 99.3 382.3 98.2 382.3 97.4 382.6 97.1 382.6 96.3 383.0 96.0 383.0 95.2 383.4 94.9 383.4 94.1 383.7 93.8 384.5 90.8 385.2 89.7 385.2 89.0 385.6 88.6 385.6 87.9 385.9 87.5 385.9 86.8 386.3 86.4 386.3 85.7 386.7 85.3 386.7 84.6 387.0 84.2 387.0 83.5 387.4 83.1 387.4 82.4 387.8 82.0 387.8 81.3 388.1 80.9 388.1 80.2 388.5 79.8 388.5 79.1 388.9 78.7 389.6 75.8 390.3 74.7 390.3 73.9 390.7 73.6 390.7 72.8 391.1 72.5 391.1 71.7 391.4 71.4 391.4 70.6 391.8 70.3 391.8 69.5 392.2 69.1 392.2 68.4 392.5 68.0 392.5 67.3 392.9 66.9 392.9 66.2 393.3 65.8 394.0 62.9 394.7 61.8 394.7 61.1 395.1 60.7 395.1 60.0 395.5 59.6 395.5 58.9 395.8 58.5 395.8 57.8 396.2 57.4 396.2 56.7 396.6 56.3 396.6 55.6 396.9 55.2 396.9 54.5 397.3 54.1 397.3 53.4 397.7 53.0 398.4 50.1 399.1 49.0 399.5 46.8 400.2 45.6 400.2 44.9 400.6 44.5 400.6 43.8 401.0 43.4 401.0 42.7 401.3 42.3 401.3 41.6 402.1 40.1 402.1 39.0 402.8 37.6 402.8 37.2 373.1 37.2 372.7 37.6 372.7 38.3 372.0 39.8 372.0 40.9 371.6 41.2 371.6 42.0 371.2 42.3 371.2 43.1 370.9 43.4 370.9 44.2 370.5 44.5 370.5 45.3 370.1 45.6 370.1 46.4 369.8 46.8 369.8 47.5 369.4 47.9 369.4 48.6 369.0 49.0 369.0 49.7 368.7 50.1 368.7 50.8 368.3 51.2 368.3 51.9 367.9 52.3 367.9 53.0 367.6 53.4 367.6 54.1 366.8 55.6 366.8 56.7 366.5 57.0 366.5 57.8 366.1 58.1 366.1 58.9 365.7 59.2 365.7 60.0 365.0 61.4 365.0 62.5 364.3 63.6 364.3 64.4 363.5 65.8 363.5 66.9 363.2 67.3 362.8 69.1 362.1 70.3 362.1 71.0 361.3 72.5 361.3 73.6 360.6 74.7 360.6 75.8 360.2 76.1 360.2 76.9 359.9 77.2 359.9 78.0 359.5 78.3 359.5 79.1 359.1 79.4 359.1 80.2 358.8 80.5 358.0 83.5 357.3 84.2 356.9 83.8 356.9 83.1 356.6 82.7 356.6 82.0 356.2 81.6 356.2 80.9 355.8 80.5 355.8 79.8 355.4 79.4 355.4 78.7 355.1 78.3 355.1 77.6 354.7 77.2 354.7 76.5 354.3 76.1 353.6 73.2 352.9 72.1 352.9 71.4 352.5 71.0 352.5 70.3 352.1 69.9 352.1 69.1 351.8 68.8 351.8 68.0 351.4 67.7 351.4 66.9 351.0 66.6 350.3 63.6 349.6 62.5 349.6 61.8 348.8 60.3 348.8 59.2 348.1 58.1 348.1 57.4 347.7 57.0 347.7 56.3 347.4 55.9 347.4 55.2 347.0 54.8 346.3 51.9 345.5 50.8 345.5 50.1 345.2 49.7 345.2 49.0 344.8 48.6 344.8 47.9 344.4 47.5 343.7 44.5 343.0 43.4 343.0 42.7 342.6 42.3 342.6 41.6 342.2 41.2 342.2 40.5 341.9 40.1 341.1 37.2 315.4 37.2 315.4 37.9 314.7 39.0 314.7 39.8 314.3 40.1 314.3 40.9 314.0 41.2 314.0 42.0 313.6 42.3 313.6 43.1 313.2 43.4 313.2 44.2 312.9 44.5 312.9 45.3 312.5 45.6 311.8 48.6 311.0 49.7 311.0 50.4 310.7 50.8 310.7 51.5 310.3 51.9 310.3 52.6 309.9 53.0 309.9 53.7 309.5 54.1 309.5 54.8 309.2 55.2 309.2 55.9 308.8 56.3 308.8 57.0 308.4 57.4 308.4 58.1 308.1 58.5 308.1 59.2 307.7 59.6 307.7 60.3 307.3 60.7 307.3 61.4 307.0 61.8 306.2 64.7 305.5 65.8 305.5 66.6 305.1 66.9 305.1 67.7 304.8 68.0 304.8 68.8 304.4 69.1 304.4 69.9 304.0 70.3 304.0 71.0 303.7 71.4 302.9 74.3 302.2 75.4 302.2 76.1 301.8 76.5 301.8 77.2 301.5 77.6 301.5 78.3 301.1 78.7 301.1 79.4 300.7 79.8 300.7 80.5 300.4 80.9 300.4 81.6 300.0 82.0 300.0 82.7 299.3 84.2 298.5 83.5 298.5 82.7 298.2 82.4 298.2 81.6 297.8 81.3 297.8 80.5 297.4 80.2 297.4 79.4 296.7 78.0 296.7 76.9 295.6 74.7 295.6 73.6 295.2 73.2 295.2 72.5 294.9 72.1 294.9 71.4 294.5 71.0 294.5 70.3 294.1 69.9 294.1 69.1 293.8 68.8 293.8 68.0 293.4 67.7 293.4 66.9 292.7 65.5 292.7 64.4 292.3 64.0 292.3 63.3 291.9 62.9 291.9 62.2 291.6 61.8 291.6 61.1 291.2 60.7 291.2 60.0 290.8 59.6 290.8 58.9 290.5 58.5 290.5 57.8 290.1 57.4 290.1 56.7 289.7 56.3 289.7 55.6 289.0 54.1 289.0 53.0 288.6 52.6 288.6 51.9 288.3 51.5 288.3 50.8 287.9 50.4 287.9 49.7 287.5 49.3 287.5 48.6 287.2 48.2 287.2 47.5 286.8 47.1 286.8 46.4 286.4 46.0 286.4 45.3 286.0 44.9 286.0 44.2 285.7 43.8 285.7 43.1 285.3 42.7 285.3 42.0 284.9 41.6 284.9 40.9 284.2 39.4 283.8 37.2ZM162.7 36.1 161.9 36.1 161.6 35.7 153.5 35.7 153.1 36.1 149.5 36.5 149.1 36.8 146.1 37.6 145.0 38.3 144.3 38.3 141.4 39.8 140.6 40.5 139.2 41.2 137.3 43.1 137.0 43.1 134.0 46.4 134.0 46.8 132.6 48.6 132.2 48.2 132.2 37.2 105.4 37.2 105.4 126.4 133.3 126.4 133.3 82.7 133.7 82.4 133.7 79.8 134.0 79.4 134.0 77.6 134.4 77.2 135.1 74.3 138.1 69.1 141.4 65.8 141.7 65.8 142.8 64.7 146.5 62.9 148.7 62.5 149.1 62.2 150.6 62.2 150.9 61.8 153.1 61.8 153.5 61.4 159.7 61.4 160.1 61.8 163.0 61.8 163.0 36.5ZM424.9 36.8 424.5 37.2 421.5 37.9 420.4 38.7 419.7 38.7 415.3 40.9 414.6 41.6 412.0 43.1 408.0 46.8 408.0 47.1 406.5 48.6 406.5 49.0 404.7 51.2 403.2 54.1 403.2 54.8 402.5 55.9 402.5 57.0 402.1 57.4 402.1 58.5 401.7 58.9 401.7 60.7 401.3 61.1 401.3 67.7 401.7 68.0 401.7 69.9 402.1 70.3 402.1 71.4 402.5 71.7 402.8 73.6 405.4 78.3 410.2 83.1 410.5 83.1 412.4 84.6 413.5 84.9 414.2 85.7 415.7 86.0 417.5 87.1 418.2 87.1 418.6 87.5 419.3 87.5 419.7 87.9 420.4 87.9 421.9 88.6 423.0 88.6 423.4 89.0 426.0 89.3 426.3 89.7 430.0 90.1 430.4 90.4 434.0 90.8 434.4 91.2 436.2 91.2 436.6 91.5 441.0 91.9 441.4 92.3 442.8 92.3 443.2 92.7 445.8 93.0 448.7 94.5 450.9 96.7 451.3 98.2 451.7 98.5 451.7 101.5 450.9 102.6 450.9 103.3 448.0 106.2 445.8 107.3 445.0 107.3 444.7 107.7 443.2 107.7 442.8 108.1 437.0 108.1 436.6 107.7 435.1 107.7 434.8 107.3 434.0 107.3 431.1 105.9 427.8 102.6 427.1 101.1 427.1 100.4 426.7 100.0 426.7 98.5 426.3 98.2 399.9 98.2 399.9 101.5 400.2 101.8 400.2 103.7 400.6 104.0 401.0 106.6 402.1 108.8 402.1 109.5 403.6 112.5 404.3 113.2 404.7 114.3 405.8 115.4 405.8 115.8 410.2 120.2 410.5 120.2 412.7 122.0 413.8 122.4 414.6 123.1 417.5 124.6 418.2 124.6 419.3 125.3 421.5 125.7 421.9 126.1 422.6 126.1 424.1 126.8 427.1 127.2 427.4 127.5 429.6 127.5 430.0 127.9 432.6 127.9 432.9 128.3 446.5 128.3 446.9 127.9 449.5 127.9 449.8 127.5 453.5 127.2 453.9 126.8 456.4 126.4 456.8 126.1 457.5 126.1 457.9 125.7 460.8 125.0 465.2 122.8 466.0 122.0 468.5 120.6 470.4 118.7 470.8 118.7 474.4 114.7 477.4 109.5 477.4 108.8 477.7 108.4 477.7 107.7 478.5 106.2 478.5 105.1 478.8 104.8 478.8 102.9 479.2 102.6 479.2 94.9 478.8 94.5 478.8 93.0 478.5 92.7 478.5 91.5 478.1 91.2 477.7 89.3 475.9 85.7 473.3 82.7 473.3 82.4 471.5 80.5 471.1 80.5 468.5 78.3 467.4 78.0 466.7 77.2 463.8 75.8 463.0 75.8 462.7 75.4 461.9 75.4 461.6 75.0 460.8 75.0 460.5 74.7 459.7 74.7 459.4 74.3 458.6 74.3 457.2 73.6 454.2 73.2 453.9 72.8 450.2 72.5 449.8 72.1 448.0 72.1 447.6 71.7 445.8 71.7 445.4 71.4 443.2 71.4 442.8 71.0 441.0 71.0 440.6 70.6 438.8 70.6 438.4 70.3 437.3 70.3 437.0 69.9 435.9 69.9 435.5 69.5 433.7 69.1 432.2 68.0 431.8 68.0 429.6 65.8 429.3 65.1 429.3 63.3 428.9 62.9 429.3 62.5 429.6 60.3 431.8 57.8 434.4 56.3 435.1 56.3 436.6 55.6 438.4 55.6 438.8 55.2 441.7 55.2 442.1 55.6 443.6 55.6 443.9 55.9 445.0 55.9 448.0 57.4 448.7 58.1 449.1 58.1 451.7 61.1 452.0 62.5 452.4 62.9 452.4 63.6 452.8 64.0 457.9 63.6 458.3 63.3 460.5 63.3 460.8 62.9 463.4 62.9 463.8 62.5 466.0 62.5 466.3 62.2 468.5 62.2 468.9 61.8 471.5 61.8 471.9 61.4 474.1 61.4 474.4 61.1 478.8 60.7 478.8 58.5 478.5 58.1 478.5 57.0 477.7 55.9 477.4 54.1 475.9 51.2 475.2 50.4 474.8 49.3 473.7 48.2 473.7 47.9 468.9 43.1 468.5 43.1 466.3 41.2 465.2 40.9 464.5 40.1 463.0 39.4 462.3 39.4 459.7 37.9 457.9 37.6 457.5 37.2 456.4 37.2 456.1 36.8 455.0 36.8 454.6 36.5 453.5 36.5 453.1 36.1 451.7 36.1 451.3 35.7 449.5 35.7 449.1 35.4 446.1 35.4 445.8 35.0 435.1 35.0 434.8 35.4 429.6 35.7 429.3 36.1 427.8 36.1 427.4 36.5ZM206.7 35.0 206.4 35.4 203.1 35.4 202.7 35.7 200.9 35.7 200.5 36.1 199.0 36.1 198.7 36.5 195.7 36.8 194.2 37.6 192.0 37.9 190.9 38.7 190.2 38.7 187.3 40.1 186.5 40.1 185.1 41.2 180.7 43.4 179.6 44.5 179.2 44.5 178.1 45.6 177.7 45.6 176.6 46.8 176.3 46.8 170.4 52.6 170.4 53.0 168.9 54.5 168.2 55.9 166.3 58.1 163.4 64.0 163.4 64.7 162.7 65.8 162.7 66.6 162.3 66.9 162.3 67.7 161.6 69.1 161.6 70.3 160.8 71.7 160.8 73.2 160.5 73.6 160.5 75.4 160.1 75.8 160.1 79.8 159.7 80.2 159.7 82.7 160.1 83.1 160.1 87.1 160.5 87.5 160.5 89.7 160.8 90.1 160.8 91.5 161.6 93.0 161.6 94.1 161.9 94.5 161.9 95.2 162.3 95.6 163.0 98.5 164.1 100.4 164.1 101.1 165.2 102.6 166.3 105.1 167.1 105.9 168.5 108.4 171.5 111.7 171.5 112.1 174.8 115.4 175.2 115.4 177.0 117.3 177.4 117.3 178.5 118.4 178.8 118.4 179.9 119.5 180.3 119.5 182.1 120.9 188.7 124.2 189.5 124.2 190.6 125.0 191.3 125.0 191.7 125.3 192.4 125.3 193.9 126.1 195.0 126.1 195.4 126.4 197.9 126.8 198.3 127.2 199.8 127.2 200.1 127.5 202.3 127.5 202.7 127.9 206.7 127.9 207.1 128.3 213.0 128.3 213.3 127.9 217.0 127.9 217.4 127.5 219.6 127.5 220.0 127.2 221.4 127.2 221.8 126.8 222.9 126.8 223.3 126.4 225.8 126.1 226.2 125.7 226.9 125.7 227.3 125.3 230.2 124.6 232.8 123.1 233.5 123.1 235.7 122.0 236.5 121.3 237.6 120.9 238.3 120.2 238.7 120.2 239.4 119.5 242.0 118.0 249.0 111.4 249.0 111.0 251.9 107.7 253.0 105.5 253.7 104.8 254.8 102.2 255.6 101.5 255.9 100.0 257.0 98.2 257.0 97.4 257.4 97.1 258.1 94.1 258.5 93.8 258.5 92.7 258.9 92.3 258.9 91.2 259.2 90.8 259.2 89.3 259.6 89.0 259.6 86.8 260.0 86.4 260.0 77.2 259.6 76.9 259.6 74.3 259.2 73.9 259.2 72.5 258.9 72.1 258.5 69.5 258.1 69.1 258.1 68.4 257.8 68.0 257.0 65.1 256.3 64.0 256.3 63.3 254.5 59.6 253.7 58.9 253.4 57.8 252.6 57.0 251.2 54.5 249.7 53.0 249.7 52.6 244.2 47.1 243.8 47.1 242.4 45.6 242.0 45.6 240.9 44.5 240.5 44.5 238.7 43.1 237.6 42.7 236.8 42.0 231.7 39.4 231.0 39.4 229.9 38.7 229.1 38.7 228.8 38.3 228.0 38.3 227.7 37.9 226.9 37.9 225.5 37.2 224.4 37.2 224.0 36.8 222.9 36.8 222.5 36.5 221.1 36.5 220.7 36.1 219.2 36.1 218.9 35.7 216.6 35.7 216.3 35.4 213.3 35.4 213.0 35.0ZM202.3 60.7 203.4 60.7 203.8 60.3 204.9 60.3 205.3 60.0 206.7 60.0 207.1 59.6 212.6 59.6 213.0 60.0 214.8 60.0 215.2 60.3 216.3 60.3 216.6 60.7 218.5 61.1 221.4 62.5 222.2 63.3 223.3 63.6 225.1 65.5 225.5 65.5 228.8 69.1 231.3 73.9 231.3 74.7 232.1 76.1 232.1 77.6 232.4 78.0 232.4 81.6 232.8 82.0 232.4 82.4 232.4 85.7 232.1 86.0 232.1 87.1 231.7 87.5 231.3 89.3 230.6 90.4 230.2 91.9 229.5 92.7 228.8 94.1 227.7 95.2 227.7 95.6 224.7 98.5 224.4 98.5 223.3 99.6 221.1 100.7 220.3 101.5 219.6 101.5 218.5 102.2 217.7 102.2 217.4 102.6 216.6 102.6 215.2 103.3 213.3 103.3 213.0 103.7 207.1 103.7 206.7 103.3 204.9 103.3 204.5 102.9 203.4 102.9 203.1 102.6 201.2 102.2 197.6 100.4 195.4 98.5 195.0 98.5 190.9 94.1 188.7 90.1 188.7 89.3 188.4 89.0 188.4 88.2 187.6 86.8 187.6 85.3 187.3 84.9 187.3 78.7 187.6 78.3 187.6 76.9 188.0 76.5 188.7 73.6 190.6 69.9 191.7 68.8 191.7 68.4 196.1 64.0 196.5 64.0 198.3 62.5 200.5 61.4 201.2 61.4ZM0.0 13.3 0.0 126.1 0.4 126.4 0.7 126.1 1.5 126.4 27.2 126.4 27.5 126.1 32.3 126.1 32.7 126.4 35.3 126.4 35.6 126.1 40.8 126.1 41.1 126.4 51.8 126.4 52.1 126.1 62.8 126.1 63.2 125.7 65.4 125.7 65.7 125.3 67.2 125.3 67.6 125.0 70.1 124.6 70.5 124.2 71.2 124.2 71.6 123.9 72.3 123.9 72.7 123.5 75.6 122.8 83.7 118.7 84.8 117.6 85.2 117.6 87.4 115.8 87.8 115.8 90.7 112.8 91.1 112.8 91.1 112.5 93.6 109.9 93.6 109.5 95.8 106.6 97.7 102.9 97.7 102.2 98.4 101.1 98.4 100.0 98.8 99.6 98.8 98.9 99.1 98.5 99.1 97.1 99.5 96.7 99.5 94.1 99.9 93.8 99.9 90.1 99.5 89.7 99.5 87.1 99.1 86.8 98.8 84.2 98.4 83.8 98.0 82.0 95.8 77.6 95.1 76.9 94.4 75.4 90.0 70.6 89.6 70.6 85.9 67.7 84.1 66.9 83.4 66.2 80.4 64.7 80.8 64.0 81.2 64.0 83.4 62.2 83.7 62.2 88.9 57.0 88.9 56.7 91.4 53.0 91.4 52.3 92.5 50.4 92.9 48.2 93.3 47.9 93.3 46.8 93.6 46.4 94.0 40.9 93.6 40.5 93.6 37.2 93.3 36.8 92.9 34.3 92.5 33.9 92.2 32.1 90.3 28.4 89.2 27.3 89.2 26.9 88.1 25.8 88.1 25.5 85.9 23.2 85.6 23.2 82.6 20.7 79.7 19.2 78.9 18.5 78.2 18.5 77.5 17.7 76.7 17.7 74.9 16.6 74.2 16.6 72.7 15.9 71.6 15.9 71.2 15.5 70.5 15.5 69.0 14.8 67.6 14.8 67.2 14.4 65.7 14.4 65.4 14.1 63.2 14.1 62.8 13.7 59.9 13.7 59.5 13.3ZM28.6 77.6 29.0 77.2 56.2 77.2 56.5 77.6 58.0 77.6 58.4 78.0 59.5 78.0 59.9 78.3 61.7 78.7 64.3 80.2 66.8 82.4 66.8 82.7 67.9 83.8 69.4 86.8 69.4 87.9 69.8 88.2 69.8 91.9 69.4 92.3 69.0 94.1 67.9 96.3 65.0 99.3 61.0 101.5 58.8 101.8 58.4 102.2 56.5 102.2 56.2 102.6 29.0 102.6 28.6 102.2ZM28.6 35.7 29.0 35.4 31.9 35.4 32.3 35.0 38.6 35.0 38.9 35.4 42.6 35.4 43.0 35.0 51.4 35.0 51.8 35.4 54.0 35.4 54.3 35.7 55.4 35.7 55.8 36.1 57.7 36.5 58.4 37.2 59.5 37.6 62.4 40.5 63.5 42.7 63.5 43.8 63.9 44.2 63.9 46.8 63.5 47.1 63.2 49.3 62.4 50.1 62.4 50.4 59.1 53.7 58.8 53.7 58.0 54.5 57.3 54.5 56.2 55.2 54.0 55.6 53.6 55.9 29.0 55.9 28.6 55.6Z"/><g transform="translate(480.9 0)"><path fill-rule="evenodd" d="M64.5 4.6 64.4 4.8 62.1 4.8 62.0 4.9 60.1 4.9 57.9 5.1 50.8 6.4 50.2 6.6 49.8 6.6 45.1 7.9 38.5 10.4 33.0 13.1 26.2 17.4 21.5 21.1 17.2 25.4 13.2 30.1 9.8 35.1 6.5 40.9 4.0 47.0 2.2 53.0 1.0 59.2 0.6 64.5 0.5 64.6 0.5 72.1 1.2 78.4 2.5 84.9 3.8 89.0 6.8 95.8 9.5 100.5 13.5 106.2 14.8 107.8 20.0 113.0 22.0 114.8 27.0 118.5 31.0 121.0 35.8 123.5 40.8 125.5 48.1 127.8 53.0 128.8 59.8 129.5 66.4 129.6 66.5 129.5 69.4 129.5 70.9 129.2 72.4 129.2 80.2 128.0 86.1 126.5 92.4 124.2 98.5 121.2 106.1 116.5 110.8 112.8 114.2 109.5 118.6 104.8 122.0 100.0 124.6 95.4 127.4 89.2 129.1 84.2 130.6 77.5 131.1 73.6 131.1 72.4 131.4 71.2 131.6 64.6 130.9 56.9 129.9 52.2 129.9 51.6 128.1 45.5 126.1 40.6 124.1 36.6 121.1 31.9 120.9 31.8 118.6 28.6 115.9 25.4 111.9 21.4 108.2 18.4 107.8 18.1 107.6 17.9 103.1 14.9 98.2 12.1 92.6 9.6 92.2 9.6 90.5 8.9 86.4 7.6 84.0 7.1 82.6 6.6 77.8 5.6 71.9 4.9ZM63.6 30.2 69.1 30.2 74.4 31.0 79.2 32.2 83.2 33.8 85.8 35.0 88.9 36.9 91.1 38.5 92.9 40.0 96.0 43.1 98.0 45.5 100.2 48.9 102.0 52.6 103.2 56.2 104.2 60.4 104.8 64.1 104.8 69.2 104.5 70.5 104.5 71.6 104.0 74.5 102.8 79.0 101.8 81.5 99.8 85.4 96.5 90.0 94.0 92.9 90.1 96.4 85.4 99.4 82.9 100.6 79.8 101.9 76.6 102.9 72.1 103.9 67.9 104.4 62.9 104.4 60.4 104.1 56.5 103.4 52.9 102.4 49.5 101.1 45.9 99.4 42.5 97.2 39.4 94.9 37.1 92.8 34.4 89.5 32.6 87.0 30.9 83.8 29.6 80.8 28.6 77.5 27.9 74.0 27.5 70.6 27.6 64.2 28.1 60.9 29.1 56.8 30.6 52.6 32.1 49.6 34.6 45.8 36.4 43.6 40.2 39.9 43.2 37.5 45.9 35.8 50.1 33.5 56.0 31.5 56.6 31.5 57.1 31.2 59.6 30.8ZM222.5 43.4 221.0 42.1 217.4 39.6 214.5 38.1 211.4 36.9 206.1 35.6 202.5 35.1 200.8 35.1 200.6 35.0 194.6 35.1 191.5 35.6 191.0 35.9 187.6 36.6 184.1 37.9 181.6 39.1 179.2 40.6 175.2 43.9 173.5 45.8 172.0 47.9 171.4 48.2 171.0 47.5 171.0 37.8 170.6 37.1 145.1 37.2 144.8 37.6 144.8 126.0 145.1 126.6 145.5 126.8 170.6 126.8 171.1 126.4 171.4 77.4 172.1 72.5 173.1 69.4 174.9 66.1 177.0 63.8 179.2 62.0 181.0 61.0 185.0 59.5 187.5 59.0 192.4 59.0 193.9 59.2 197.4 60.2 200.4 61.8 201.9 62.9 204.2 65.4 206.0 68.5 206.8 71.0 207.0 71.4 207.8 75.5 207.9 78.9 208.0 79.0 208.0 125.9 208.2 126.5 209.1 126.8 223.9 126.8 224.0 126.6 233.9 126.8 234.5 126.4 234.6 126.1 234.6 96.1 234.8 96.0 234.6 71.6 233.9 64.5 233.1 61.1 231.9 57.1 229.9 52.6 227.1 48.4 225.5 46.4Z"/><path class="bwc" fill-rule="evenodd" d="M257.0 50.4 254.5 53.6 252.5 56.9 250.2 61.6 248.2 67.2 248.2 67.8 248.0 68.2 247.0 72.6 247.0 73.5 246.8 74.2 246.8 75.4 246.5 76.4 246.4 79.9 246.2 80.0 246.5 86.6 247.0 91.6 248.0 96.4 249.5 101.0 251.5 105.6 253.5 109.0 256.0 112.5 258.9 115.8 262.9 119.5 265.8 121.6 269.2 123.8 272.9 125.5 277.0 127.0 281.6 128.0 287.8 128.8 289.8 128.8 289.9 128.9 294.9 128.8 295.8 128.5 296.6 128.5 297.2 128.2 298.0 128.2 298.5 128.0 299.1 128.0 301.9 127.2 306.6 125.5 310.1 123.8 312.4 122.2 315.1 120.0 318.9 116.0 320.0 114.4 320.6 114.0 321.0 114.6 320.9 126.1 321.2 126.8 335.1 126.8 335.2 126.6 346.8 126.8 347.4 126.5 347.5 126.0 347.6 111.2 347.5 111.1 347.5 44.6 347.4 44.5 347.4 38.2 347.5 37.9 347.2 37.2 347.0 37.1 321.2 37.2 321.0 37.4 320.9 37.8 320.9 48.4 320.8 49.2 320.2 49.4 317.5 45.6 314.4 42.6 312.8 41.4 308.9 38.9 305.4 37.2 301.0 35.9 294.8 34.9 288.9 34.6 283.9 35.1 281.1 35.6 280.6 35.9 280.0 35.9 275.9 37.1 272.8 38.4 269.1 40.1 266.2 41.9 262.8 44.6ZM293.6 58.5 298.9 58.4 302.6 59.0 306.6 60.2 309.2 61.5 311.6 63.0 313.9 64.8 315.8 66.6 317.8 69.4 319.5 73.1 320.2 75.6 320.8 78.1 320.9 80.6 321.0 80.8 321.0 83.4 320.5 87.0 319.2 91.1 318.5 92.8 316.8 95.5 313.6 98.9 312.1 100.1 309.9 101.6 307.5 102.9 305.0 103.9 301.0 104.9 298.8 105.1 295.5 105.1 292.0 104.6 289.2 103.9 286.6 102.9 282.5 100.6 280.9 99.4 278.6 97.1 276.4 94.1 274.6 90.8 273.4 86.1 273.4 85.2 273.1 84.2 273.1 79.1 273.6 76.4 274.1 74.5 275.1 71.9 277.4 67.9 278.8 66.1 280.8 64.1 282.1 63.0 284.5 61.5 289.2 59.5ZM364.6 37.1 364.1 37.5 364.0 38.0 364.0 47.1 364.1 47.2 364.0 125.6 364.1 126.2 364.6 126.6 390.0 126.6 390.6 126.2 390.8 125.8 390.8 113.2 390.9 113.1 390.9 105.6 390.8 105.5 390.9 37.8 390.6 37.2 390.4 37.1ZM377.0 0.5 373.8 0.9 370.9 1.9 367.8 3.6 365.2 5.9 363.8 8.1 362.8 10.8 362.4 12.9 362.4 16.2 363.0 19.1 363.8 21.0 365.2 23.2 367.5 25.5 369.8 27.0 372.1 28.0 375.2 28.8 378.1 28.9 380.9 28.5 382.8 28.0 384.6 27.2 387.4 25.5 389.4 23.6 390.9 21.6 391.9 19.6 392.6 17.0 392.8 13.8 392.4 11.2 391.6 8.9 390.5 6.9 388.6 4.6 386.1 2.9 382.8 1.4 379.4 0.6ZM463.1 36.5 462.8 36.4 456.2 36.4 454.0 36.6 449.5 37.6 445.1 39.4 443.2 40.5 441.1 42.1 438.6 44.6 435.2 48.9 433.9 51.5 433.4 52.0 433.0 51.5 432.9 37.5 432.4 37.1 407.9 37.1 407.5 37.5 407.2 101.1 407.4 101.2 407.4 124.2 407.5 124.4 407.5 126.2 407.8 126.5 408.1 126.6 413.9 126.6 414.0 126.8 422.4 126.8 422.5 126.6 433.2 126.6 433.9 126.4 434.0 126.0 434.0 115.6 434.1 115.5 434.0 85.1 434.6 79.1 435.4 75.9 436.4 73.1 437.1 71.6 438.9 69.1 442.4 66.0 445.1 64.2 448.8 62.8 452.5 62.0 456.1 61.6 458.1 61.6 458.2 61.5 460.0 61.5 460.1 61.6 463.1 61.6 463.4 61.5 463.6 60.5 463.6 47.2 463.5 47.1 463.5 37.0Z"/></g></g></svg>"""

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
    "velvetloom.net", "havenclick.com", "defeated.xxx", "jaya9bangla.com", "turbohost65.online", "luugy.com",   // AnimeLok click-under (dating survey, 2026-12-13)   // Hanime / HentaiHaven advert videos; jaya9bangla.com = betting/casino popup (MLSBD incident 2026-12-05)
    // Well-known popunder / push-ad networks (2026-12-25: button clicks redirected to other sites)
    "ad-maven.com", "clickaine.com", "evadav.com", "rollerads.com", "pushground.com", "richads.com",
    "popmyads.com", "galaksion.com", "bidvertiser.com", "yllix.com", "adversal.com", "infolinks.com",
    "content.ad", "zergnet.com", "plista.com", "ligatus.com", "teads.tv", "sharethrough.com",
    "triplelift.com", "sovrn.com", "onesignal.com", "pushwoosh.com", "popunder.net", "adpop.me",
    "cardiaccrystaleternity.com"   // popunder redirect seen on Ruposh phone 2026-12-25 (123av click)
)

/** Playmogo / Dood: reads the player page and its /pass_md5/ answer from inside the page itself and returns "OK|video address|player page" (or "NO:reason"). */
private const val DOOD_JS = """(function(){try{
function g(u,h){var x=new XMLHttpRequest();x.open('GET',u,false);if(h)x.setRequestHeader('X-Requested-With','XMLHttpRequest');x.send();return x.status==200?String(x.responseText||''):''}
var re=/\/pass_md5\/[A-Za-z0-9_\-\/]+/;
var t='';try{t=document.documentElement.outerHTML}catch(e){}
var m=re.exec(t);
var id=(/\/(?:d|e|v)\/([A-Za-z0-9]+)/.exec(location.pathname)||[])[1]||'';
var ep=id?location.origin+'/e/'+id:location.href;
if(!m&&id){t=g('/e/'+id);m=re.exec(t)}
if(!m)return 'NO:no pass_md5 ('+t.length+')';
var tok=m[0].split('/').pop();
var b=g(m[0],1).trim();
if(b.indexOf('http')!==0)return 'NO:pass_md5 gave '+b.slice(0,20);
var c='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789',s='';
for(var i=0;i<10;i++)s+=c.charAt(Math.floor(Math.random()*c.length));
return 'OK|'+b+s+'?token='+tok+'&expiry='+Date.now()+'|'+ep}catch(e){return 'NO:'+e}})()"""

/** A small preview / trailer clip (thumbnail hover video such as .../preview.mp4): never the real video. */
private val CLIP_RE = Regex("(?i)/(preview|trailer|teaser|promo)[^/]*\\.(mp4|webm|m4v)(\\?|$)")
private fun isClipUrl(u: String): Boolean = CLIP_RE.containsMatchIn(u)

/** The 1DM "how to download" guide video MovieLinkBD puts on its download pages
    (img.movielinkapp.com/vid/mlbd-1dm-guide.mp4): never the real video — it is
    the only video on those pages, so without this the browser would offer it as
    THE video. Only this one file: the host also serves the site's images, so it
    is never blocked as a whole. */
private val GUIDE_VIDEO_RE = Regex("(?i)://img\\.movielinkapp\\.com/vid/mlbd-1dm-guide\\.mp4(\\?|#|$)")
private fun isGuideVideo(u: String): Boolean = GUIDE_VIDEO_RE.containsMatchIn(u)

private fun isAdHost(h: String): Boolean {
    val host = h.lowercase()
    for (d in AD_HOSTS) if (host == d || host.endsWith(".$d")) return true
    return false
}

/** Main part of a host name (m.example.com -> example.com), enough to tell "same website" from "other website". */
private fun siteOf(h: String): String {
    val p = h.lowercase().split('.')
    if (p.size <= 2) return h.lowercase()
    val two = p[p.size - 2]
    return if (p.last().length == 2 && (two == "co" || two == "com" || two == "org" || two == "net" || two == "gov" || two == "ac")) p.takeLast(3).joinToString(".") else p.takeLast(2).joinToString(".")
}

// Places that sites push people to without asking (social pages, chat apps). Blocked when a page sends you there on its own.
private val PUSH_HOSTS = listOf(
    "t.me", "telegram.me", "telegram.org", "telegram.dog", "facebook.com", "fb.com", "fb.me", "fb.watch", "m.me",
    "wa.me", "whatsapp.com", "instagram.com", "tiktok.com", "twitter.com", "x.com", "snapchat.com"
)

private fun isPushHost(h: String): Boolean {
    val host = h.lowercase()
    for (d in PUSH_HOSTS) if (host == d || host.endsWith(".$d")) return true
    return false
}

// Destinations a deliberate tap legitimately goes cross-site to: sign-in / OAuth,
// payment checkout, video embeds and link shorteners (whose redirect chain is then
// followed). Social hosts count only on their login/share paths, never as a bare
// push destination. A download file extension in the path also counts.
private val LEGIT_HOP_HOSTS = listOf(
    "accounts.google.com", "appleid.apple.com", "login.microsoftonline.com", "login.live.com",
    "accounts.spotify.com", "id.twitch.tv", "discord.com", "github.com",
    "paypal.com", "checkout.stripe.com", "razorpay.com", "paddle.com", "gumroad.com",
    "lemonsqueezy.com", "sslcommerz.com", "aamarpay.com", "shurjopay.com", "bkash.com", "nagad.com.bd",
    "youtube.com", "youtube-nocookie.com", "youtu.be", "player.vimeo.com", "dailymotion.com",
    "streamable.com", "player.twitch.tv",
    "bit.ly", "tinyurl.com", "t.co", "goo.gl", "rb.gy", "cutt.ly", "shorturl.at", "is.gd", "v.gd",
    "ow.ly", "buff.ly", "rebrand.ly", "bl.ink", "short.io", "lnkd.in", "amzn.to", "s.id"
)
private val LEGIT_HOP_PATH = Regex("(?i)/(oauth2?|auth|login|signin|sign-in|dialog|sharer|checkout|payment|pay|embed)(/|\\?|$)")
private val DOWNLOAD_PATH = Regex("(?i)\\.(zip|rar|7z|apk|mp4|mkv|avi|mov|mp3|pdf|exe|dmg|iso|tar|gz|epub)(\\?|#|$)")
private fun isLegitHop(h: String, path: String): Boolean {
    val host = h.lowercase()
    if (host.startsWith("auth.") || host.startsWith("login.") || host.startsWith("accounts.") ||
        host.startsWith("sso.") || host.startsWith("oauth.") || host.startsWith("checkout.")) return true
    for (d in LEGIT_HOP_HOSTS) if (host == d || host.endsWith(".$d")) {
        // discord/github main pages are push-like; only their auth paths are legit hops
        if ((d == "discord.com" || d == "github.com") && !LEGIT_HOP_PATH.containsMatchIn(path)) continue
        return true
    }
    if (isPushHost(host)) return LEGIT_HOP_PATH.containsMatchIn(path)
    if (DOWNLOAD_PATH.containsMatchIn(path)) return true
    return false
}

/** JavGG / JAV GIGA pages only (javgg.*, javgiga.*, javhot.* — the registrable label must match
    exactly, so look-alikes such as eviljavgg.com or javgg.evil.com never count). Their play
    buttons fire popunders and top-frame ad hops inside the hidden resolve browser. */
private fun isJavGgGigaHost(h: String): Boolean =
    siteOf(h).substringBefore('.') in setOf("javgg", "javgiga", "javhot")

/** Embed hosts a JavGG / JAV GIGA page may legitimately send the top frame to (their players):
    dood/myvidplay, vidara, vidhide/earnvid, streamwish, voe and sexjavhd.online. The label
    match tolerates rotating suffixes/TLDs (doodstream, vidhidepro, voe.sx ...). */
private fun isJavEmbedHost(h: String): Boolean {
    val host = h.lowercase()
    if (host == "sexjavhd.online" || host.endsWith(".sexjavhd.online")) return true
    val label = siteOf(host).substringBefore('.')
    return listOf("dood", "myvidplay", "vidara", "vidhide", "earnvid", "streamwish", "voe")
        .any { label == it || label.startsWith(it) }
}

/** Same colour with a different opacity (0..1). */
private fun withAlpha(c: Int, a: Float): Int =
    (c and 0x00FFFFFF) or ((a.coerceIn(0f, 1f) * 255f + 0.5f).toInt() shl 24)

/** Multiplies the colour's own opacity by f. */
private fun scaleAlpha(c: Int, f: Float): Int = withAlpha(c, ((c ushr 24) / 255f) * f)

/** Light tap vibration, like the buttons of the app itself. */
private fun buzz(v: View) {
    try {
        v.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
    } catch (_: Throwable) {
    }
}

/**
 * The app's "glass" surface, drawn by hand: soft gradient, thin edge, bright line on top, darker bottom,
 * and (optionally) a soft glow around it. insetPx keeps free space around the shape so the glow has room.
 */
private class GlassDrawable(
    private val d: Float,
    private val radiusPx: Float,   // below 0 = fully round (pill or circle)
    private val light: Boolean,
    private val tint: Int = 0,     // 0 = plain glass, otherwise tinted with this colour
    private val glow: Int = 0,     // 0 = no glow
    private val insetPx: Float = 0f,
    private val topOnly: Boolean = false,
    private val frost: Boolean = false   // dark/light see-through backing so content behind stays calm
) : Drawable() {
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val edge = Paint(Paint.ANTI_ALIAS_FLAG)
    private val shine = Paint(Paint.ANTI_ALIAS_FLAG)
    private val shade = Paint(Paint.ANTI_ALIAS_FLAG)
    private val halo = Paint(Paint.ANTI_ALIAS_FLAG)
    private val back = Paint(Paint.ANTI_ALIAS_FLAG)
    private val body = RectF()
    private val path = Path()
    private var rad = 0f
    private var shadeTop = 0f

    init {
        back.color = if (light) 0xB3F2F0EB.toInt() else 0x990A0A0A.toInt()
        edge.style = Paint.Style.STROKE
        edge.strokeWidth = d
        edge.color = if (tint != 0) withAlpha(tint, 0.5f) else if (light) 0x1F000000 else 0x24FFFFFF
        shine.style = Paint.Style.STROKE
        shine.strokeWidth = d
        shine.strokeCap = Paint.Cap.ROUND
        if (glow != 0) {
            halo.shader = RadialGradient(
                0f, 0f, 1f,
                intArrayOf(
                    withAlpha(glow, if (light) 0.26f else 0.46f),
                    withAlpha(glow, if (light) 0.12f else 0.20f),
                    withAlpha(glow, 0f)
                ),
                floatArrayOf(0f, 0.65f, 1f), Shader.TileMode.CLAMP
            )
        }
    }

    override fun onBoundsChange(b: Rect) {
        val hw = d / 2f   // half of the edge line width: keeps the whole line inside the view
        body.set(b.left + insetPx + hw, b.top + insetPx + hw, b.right - insetPx - hw, b.bottom - insetPx - hw)
        val half = min(body.width(), body.height()) / 2f
        rad = if (radiusPx < 0f) half else min(radiusPx, half)
        path.reset()
        if (topOnly) {
            path.addRoundRect(body, floatArrayOf(rad, rad, rad, rad, 0f, 0f, 0f, 0f), Path.Direction.CW)
        } else {
            path.addRoundRect(body, rad, rad, Path.Direction.CW)
        }
        val c0: Int
        val c1: Int
        if (tint != 0) {
            c0 = withAlpha(tint, 0.20f)
            c1 = withAlpha(tint, 0.05f)
        } else if (light) {
            c0 = 0xE6FFFFFF.toInt()
            c1 = 0x80FFFFFF.toInt()
        } else {
            c0 = 0x1FFFFFFF
            c1 = 0x08FFFFFF
        }
        fill.shader = LinearGradient(
            body.left + body.width() * 0.2f, body.top, body.right - body.width() * 0.2f, body.bottom,
            intArrayOf(c0, c1, c1), floatArrayOf(0f, 0.6f, 1f), Shader.TileMode.CLAMP
        )
        val sh = if (light) 0xFFFFFFFF.toInt() else 0x59FFFFFF
        shine.shader = LinearGradient(
            body.left, 0f, body.right, 0f,
            intArrayOf(sh and 0x00FFFFFF, sh, sh and 0x00FFFFFF), floatArrayOf(0f, 0.5f, 1f), Shader.TileMode.CLAMP
        )
        shadeTop = body.bottom - body.height() * 0.45f
        shade.shader = LinearGradient(
            0f, shadeTop, 0f, body.bottom,
            0x00000000, if (light) 0x0F000000 else 0x3D000000, Shader.TileMode.CLAMP
        )
    }

    override fun draw(c: Canvas) {
        val b = bounds
        if (b.isEmpty) return
        if (glow != 0) {
            c.save()
            c.translate(b.exactCenterX(), b.exactCenterY())
            c.scale(b.width() / 2f, b.height() / 2f)
            c.drawCircle(0f, 0f, 1f, halo)
            c.restore()
        }
        if (frost) c.drawPath(path, back)
        c.drawPath(path, fill)
        if (!topOnly) {
            c.save()
            c.clipPath(path)
            c.drawRect(body.left, shadeTop, body.right, body.bottom, shade)
            c.restore()
        }
        c.drawPath(path, edge)
        val y = body.top + d * 1.2f
        var x0 = body.left + rad * 0.75f
        var x1 = body.right - rad * 0.75f
        if (x1 - x0 < d * 6f) {
            x0 = body.centerX() - d * 3f
            x1 = body.centerX() + d * 3f
        }
        // a perfect circle has no flat top, so a straight highlight there only looks like a stray white line
        val circle = radiusPx < 0f && Math.abs(body.width() - body.height()) < d * 2f
        if (!circle) c.drawLine(x0, y, x1, y, shine)
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(cf: ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/** The soft background of the app: dark (or light) base with two faint glows in the corners. */
private class Ambient(private val base: Int, c1: Int, c2: Int) : Drawable() {
    var shiftY = 0f   // keyboard height: the glows are drawn as if the window were still full size
    private val p1 = Paint(Paint.ANTI_ALIAS_FLAG)
    private val p2 = Paint(Paint.ANTI_ALIAS_FLAG)

    init {
        p1.shader = RadialGradient(
            0f, 0f, 1f, intArrayOf(c1, c1 and 0x00FFFFFF, c1 and 0x00FFFFFF),
            floatArrayOf(0f, 0.6f, 1f), Shader.TileMode.CLAMP
        )
        p2.shader = RadialGradient(
            0f, 0f, 1f, intArrayOf(c2, c2 and 0x00FFFFFF, c2 and 0x00FFFFFF),
            floatArrayOf(0f, 0.6f, 1f), Shader.TileMode.CLAMP
        )
    }

    override fun draw(c: Canvas) {
        val w = bounds.width().toFloat()
        val h = bounds.height().toFloat() + shiftY
        if (w <= 0f || h <= 0f) return
        c.drawColor(base)
        c.save()
        c.translate(bounds.left + w * 0.1f, bounds.top - h * 0.05f)
        c.scale(w * 2f, h * 0.5f)
        c.drawCircle(0f, 0f, 1f, p1)
        c.restore()
        c.save()
        c.translate(bounds.right.toFloat(), bounds.top + h)
        c.scale(w * 1.5f, h * 0.47f)
        c.drawCircle(0f, 0f, 1f, p2)
        c.restore()
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(cf: ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/** Small line icons drawn by hand, with a press effect: shrinks, glows, and gives a light vibration. */
private class Ico(ctx: Context, private var kind: Int, desc: String = "") : View(ctx) {
    private val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val gp = Paint(Paint.ANTI_ALIAS_FLAG)
    private val path = Path()
    private val pa = Path()
    private val pb = Path()
    private var glowCol = 0
    private var glowShader: Shader? = null
    private var rest = 0f      // steady glow (for example while videos are found)
    private var press = 0f     // glow while a finger is down
    private var anim: ValueAnimator? = null
    var touchFx = true

    init {
        isClickable = true
        if (desc.isNotEmpty()) contentDescription = desc
    }

    fun tint(col: Int) {
        p.color = col
        invalidate()
    }

    fun glowColor(c: Int) {
        glowCol = c
        glowShader = null
        invalidate()
    }

    fun steady(level: Float) {
        if (rest == level) return
        rest = level
        invalidate()
    }

    fun show(k: Int) {
        if (kind != k) {
            kind = k
            rotation = -90f
            animate().rotation(0f).setDuration(240).setInterpolator(DecelerateInterpolator()).start()
            invalidate()
        }
    }

    /** A little "pop" to say that something new arrived. */
    fun pop() {
        animate().cancel()
        animate().scaleX(1.25f).scaleY(1.25f).setDuration(120).withEndAction {
            animate().scaleX(1f).scaleY(1f).setDuration(320).setInterpolator(OvershootInterpolator(3f)).start()
        }.start()
    }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        glowShader = null
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (!touchFx) return false
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                buzz(this)
                animate().scaleX(0.88f).scaleY(0.88f).setDuration(90).setInterpolator(DecelerateInterpolator()).start()
                pressTo(1f)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                animate().scaleX(1f).scaleY(1f).setDuration(280).setInterpolator(OvershootInterpolator(2.4f)).start()
                pressTo(0f)
            }
        }
        return super.onTouchEvent(e)
    }

    private fun pressTo(target: Float) {
        anim?.cancel()
        val a = ValueAnimator.ofFloat(press, target)
        a.duration = if (target > 0f) 90L else 340L
        a.addUpdateListener {
            press = it.animatedValue as Float
            invalidate()
        }
        anim = a
        a.start()
    }

    override fun onDetachedFromWindow() {
        anim?.cancel()
        super.onDetachedFromWindow()
    }

    override fun onDraw(c: Canvas) {
        val sz = min(width, height).toFloat()
        val cx = width / 2f
        val cy = height / 2f

        val g = max(rest, press)
        if (g > 0.01f && glowCol != 0) {
            val r0 = sz / 2f
            var sh = glowShader
            if (sh == null) {
                sh = RadialGradient(
                    cx, cy, r0,
                    intArrayOf(glowCol, scaleAlpha(glowCol, 0.35f), withAlpha(glowCol, 0f)),
                    floatArrayOf(0f, 0.6f, 1f), Shader.TileMode.CLAMP
                )
                glowShader = sh
            }
            gp.shader = sh
            gp.alpha = (g.coerceIn(0f, 1f) * 255f).toInt()
            c.drawCircle(cx, cy, r0, gp)
        }

        val s = sz * 0.2f
        p.strokeWidth = sz * 0.058f
        p.style = Paint.Style.STROKE
        p.pathEffect = null
        when (kind) {
            I_CLOSE -> {
                val q = s * 0.78f
                c.drawLine(cx - q, cy - q, cx + q, cy + q, p)
                c.drawLine(cx + q, cy - q, cx - q, cy + q, p)
            }
            I_RELOAD -> {
                // two thick arrows chasing each other (the second one is the first turned half a circle)
                val u = s * 0.78f
                val tw = u * 0.5f
                val oval = RectF(cx - u, cy - u, cx + u, cy + u)
                val th = Math.toRadians(340.0)
                val ex = cos(th).toFloat()   // from the centre towards the end of the arrow
                val ey = sin(th).toFloat()
                val tx = -ey                 // direction the arrow travels (clockwise)
                val ty = ex
                for (k in 0..1) {
                    c.save()
                    c.rotate(180f * k, cx, cy)
                    p.style = Paint.Style.STROKE
                    p.strokeWidth = tw
                    c.drawArc(oval, 232f, 108f, false, p)
                    val bx = cx + u * ex
                    val by = cy + u * ey
                    val hw = tw * 1.15f
                    val hl = tw * 1.75f
                    path.reset()
                    path.moveTo(bx + hw * ex, by + hw * ey)
                    path.lineTo(bx - hw * ex, by - hw * ey)
                    path.lineTo(bx + hl * tx, by + hl * ty)
                    path.close()
                    p.style = Paint.Style.FILL_AND_STROKE
                    p.strokeWidth = tw * 0.25f
                    c.drawPath(path, p)
                    c.restore()
                }
            }
            I_BACK, I_FWD -> {
                val d = if (kind == I_BACK) -1f else 1f
                path.reset()
                path.moveTo(cx - d * 0.5f * s, cy - 1.05f * s)
                path.lineTo(cx + d * 0.55f * s, cy)
                path.lineTo(cx - d * 0.5f * s, cy + 1.05f * s)
                c.drawPath(path, p)
            }
            I_HOME -> {
                p.pathEffect = android.graphics.CornerPathEffect(s * 0.3f)
                path.reset()
                path.moveTo(cx - 1.05f * s, cy + 1.0f * s)
                path.lineTo(cx - 1.05f * s, cy - 0.1f * s)
                path.lineTo(cx, cy - 1.1f * s)
                path.lineTo(cx + 1.05f * s, cy - 0.1f * s)
                path.lineTo(cx + 1.05f * s, cy + 1.0f * s)
                path.close()
                c.drawPath(path, p)
                path.reset()
                path.moveTo(cx - 0.32f * s, cy + 1.0f * s)
                path.lineTo(cx - 0.32f * s, cy + 0.35f * s)
                path.lineTo(cx + 0.32f * s, cy + 0.35f * s)
                path.lineTo(cx + 0.32f * s, cy + 1.0f * s)
                c.drawPath(path, p)
                p.pathEffect = null
            }
            I_MORE -> {
                p.style = Paint.Style.FILL
                val r = sz * 0.05f
                c.drawCircle(cx - s, cy, r, p)
                c.drawCircle(cx, cy, r, p)
                c.drawCircle(cx + s, cy, r, p)
            }
            I_PLAY -> {
                p.style = Paint.Style.FILL_AND_STROKE
                p.strokeWidth = sz * 0.03f
                path.reset()
                path.moveTo(cx - 0.55f * s, cy - 0.85f * s)
                path.lineTo(cx + 0.9f * s, cy)
                path.lineTo(cx - 0.55f * s, cy + 0.85f * s)
                path.close()
                c.drawPath(path, p)
            }
            I_LOCK -> {
                val u = sz * 0.17f
                c.drawRoundRect(RectF(cx - u, cy - 0.1f * u, cx + u, cy + 1.1f * u), u * 0.25f, u * 0.25f, p)
                path.reset()
                path.moveTo(cx - 0.6f * u, cy - 0.1f * u)
                path.lineTo(cx - 0.6f * u, cy - 0.8f * u)
                path.arcTo(RectF(cx - 0.6f * u, cy - 1.4f * u, cx + 0.6f * u, cy - 0.2f * u), 180f, 180f)
                path.lineTo(cx + 0.6f * u, cy - 0.1f * u)
                c.drawPath(path, p)
            }
            I_SEARCH -> {
                val r = s * 0.8f
                c.drawCircle(cx - 0.2f * s, cy - 0.2f * s, r, p)
                c.drawLine(cx + 0.4f * s, cy + 0.4f * s, cx + 1.05f * s, cy + 1.05f * s, p)
            }
            I_COPY -> {
                c.drawRoundRect(RectF(cx - 1.0f * s, cy - 0.5f * s, cx + 0.6f * s, cy + 1.1f * s), s * 0.3f, s * 0.3f, p)
                path.reset()
                path.moveTo(cx - 0.4f * s, cy - 0.5f * s)
                path.lineTo(cx - 0.4f * s, cy - 1.1f * s)
                path.lineTo(cx + 1.2f * s, cy - 1.1f * s)
                path.lineTo(cx + 1.2f * s, cy + 0.5f * s)
                path.lineTo(cx + 0.6f * s, cy + 0.5f * s)
                c.drawPath(path, p)
            }
            I_CHECK -> {
                path.reset()
                path.moveTo(cx - 1.0f * s, cy + 0.05f * s)
                path.lineTo(cx - 0.3f * s, cy + 0.75f * s)
                path.lineTo(cx + 1.1f * s, cy - 0.8f * s)
                c.drawPath(path, p)
            }
            I_NEWTAB -> {
                c.drawRoundRect(RectF(cx - 1.05f * s, cy - 1.05f * s, cx + 1.05f * s, cy + 1.05f * s), s * 0.45f, s * 0.45f, p)
                c.drawLine(cx - 0.5f * s, cy, cx + 0.5f * s, cy, p)
                c.drawLine(cx, cy - 0.5f * s, cx, cy + 0.5f * s, p)
            }
            I_TABS -> {
                c.drawRoundRect(RectF(cx - 1.1f * s, cy - 0.9f * s, cx + 1.1f * s, cy + 0.95f * s), s * 0.4f, s * 0.4f, p)
                c.drawLine(cx - 1.1f * s, cy - 0.25f * s, cx + 1.1f * s, cy - 0.25f * s, p)
                c.drawLine(cx - 0.6f * s, cy - 0.58f * s, cx - 0.5f * s, cy - 0.58f * s, p)
            }
            I_STAR -> {
                path.reset()
                for (i in 0 until 10) {
                    val rr = if (i % 2 == 0) 1.15f * s else 0.5f * s
                    val a = Math.toRadians((-90 + i * 36).toDouble())
                    val px = cx + rr * cos(a).toFloat()
                    val py = cy + 0.05f * s + rr * sin(a).toFloat()
                    if (i == 0) path.moveTo(px, py) else path.lineTo(px, py)
                }
                path.close()
                c.drawPath(path, p)
            }
            I_FIND -> {
                c.drawCircle(cx - 0.15f * s, cy - 0.15f * s, 0.8f * s, p)
                c.drawLine(cx + 0.45f * s, cy + 0.45f * s, cx + 1.1f * s, cy + 1.1f * s, p)
                c.drawLine(cx - 0.5f * s, cy - 0.15f * s, cx + 0.2f * s, cy - 0.15f * s, p)
            }
            I_SHARE -> {
                val nr = 0.3f * s
                c.drawCircle(cx - 0.8f * s, cy, nr, p)
                c.drawCircle(cx + 0.8f * s, cy - 0.8f * s, nr, p)
                c.drawCircle(cx + 0.8f * s, cy + 0.8f * s, nr, p)
                c.drawLine(cx - 0.52f * s, cy - 0.14f * s, cx + 0.54f * s, cy - 0.66f * s, p)
                c.drawLine(cx - 0.52f * s, cy + 0.14f * s, cx + 0.54f * s, cy + 0.66f * s, p)
            }
            I_SHIELD -> {
                path.reset()
                path.moveTo(cx, cy - 1.15f * s)
                path.lineTo(cx + 0.95f * s, cy - 0.75f * s)
                path.lineTo(cx + 0.95f * s, cy + 0.1f * s)
                path.cubicTo(cx + 0.95f * s, cy + 0.7f * s, cx + 0.5f * s, cy + 1.0f * s, cx, cy + 1.2f * s)
                path.cubicTo(cx - 0.5f * s, cy + 1.0f * s, cx - 0.95f * s, cy + 0.7f * s, cx - 0.95f * s, cy + 0.1f * s)
                path.lineTo(cx - 0.95f * s, cy - 0.75f * s)
                path.close()
                c.drawPath(path, p)
                path.reset()
                path.moveTo(cx - 0.4f * s, cy + 0.05f * s)
                path.lineTo(cx - 0.1f * s, cy + 0.38f * s)
                path.lineTo(cx + 0.45f * s, cy - 0.3f * s)
                c.drawPath(path, p)
            }
            I_MOON -> {
                pa.reset()
                pa.addCircle(cx - 0.1f * s, cy, 1.05f * s, Path.Direction.CW)
                pb.reset()
                pb.addCircle(cx + 0.55f * s, cy - 0.45f * s, 0.85f * s, Path.Direction.CW)
                path.reset()
                if (path.op(pa, pb, Path.Op.DIFFERENCE)) c.drawPath(path, p) else c.drawPath(pa, p)
            }
            I_DESKTOP -> {
                c.drawRoundRect(RectF(cx - 1.15f * s, cy - 0.95f * s, cx + 1.15f * s, cy + 0.55f * s), s * 0.25f, s * 0.25f, p)
                c.drawLine(cx, cy + 0.55f * s, cx, cy + 1.0f * s, p)
                c.drawLine(cx - 0.55f * s, cy + 1.0f * s, cx + 0.55f * s, cy + 1.0f * s, p)
            }
            I_TRANSLATE -> {
                c.drawCircle(cx, cy, 1.1f * s, p)
                c.drawLine(cx - 1.1f * s, cy, cx + 1.1f * s, cy, p)
                path.reset()
                path.moveTo(cx, cy - 1.1f * s)
                path.cubicTo(cx - 0.75f * s, cy - 0.35f * s, cx - 0.75f * s, cy + 0.35f * s, cx, cy + 1.1f * s)
                path.cubicTo(cx + 0.75f * s, cy + 0.35f * s, cx + 0.75f * s, cy - 0.35f * s, cx, cy - 1.1f * s)
                c.drawPath(path, p)
            }
            I_LINK -> {
                c.save()
                c.rotate(-45f, cx, cy)
                c.drawRoundRect(RectF(cx - 1.25f * s, cy - 0.5f * s, cx + 0.25f * s, cy + 0.5f * s), s * 0.5f, s * 0.5f, p)
                c.drawRoundRect(RectF(cx - 0.25f * s, cy - 0.5f * s, cx + 1.25f * s, cy + 0.5f * s), s * 0.5f, s * 0.5f, p)
                c.restore()
            }
            I_TRASH -> {
                c.drawLine(cx - 1.05f * s, cy - 0.7f * s, cx + 1.05f * s, cy - 0.7f * s, p)
                path.reset()
                path.moveTo(cx - 0.35f * s, cy - 0.7f * s)
                path.lineTo(cx - 0.35f * s, cy - 1.05f * s)
                path.lineTo(cx + 0.35f * s, cy - 1.05f * s)
                path.lineTo(cx + 0.35f * s, cy - 0.7f * s)
                c.drawPath(path, p)
                path.reset()
                path.moveTo(cx - 0.8f * s, cy - 0.7f * s)
                path.lineTo(cx - 0.65f * s, cy + 1.05f * s)
                path.lineTo(cx + 0.65f * s, cy + 1.05f * s)
                path.lineTo(cx + 0.8f * s, cy - 0.7f * s)
                c.drawPath(path, p)
                c.drawLine(cx - 0.25f * s, cy - 0.2f * s, cx - 0.25f * s, cy + 0.65f * s, p)
                c.drawLine(cx + 0.25f * s, cy - 0.2f * s, cx + 0.25f * s, cy + 0.65f * s, p)
            }
            I_DOWNLOAD -> {
                c.drawLine(cx, cy - 1.05f * s, cx, cy + 0.55f * s, p)
                path.reset()
                path.moveTo(cx - 0.7f * s, cy - 0.15f * s)
                path.lineTo(cx, cy + 0.55f * s)
                path.lineTo(cx + 0.7f * s, cy - 0.15f * s)
                c.drawPath(path, p)
                path.reset()
                path.moveTo(cx - 1.1f * s, cy + 0.45f * s)
                path.lineTo(cx - 1.1f * s, cy + 1.1f * s)
                path.lineTo(cx + 1.1f * s, cy + 1.1f * s)
                path.lineTo(cx + 1.1f * s, cy + 0.45f * s)
                c.drawPath(path, p)
            }
            I_STORAGE -> {
                c.drawRoundRect(RectF(cx - 1.1f * s, cy - 1.1f * s, cx + 1.1f * s, cy - 0.1f * s), s * 0.3f, s * 0.3f, p)
                c.drawRoundRect(RectF(cx - 1.1f * s, cy + 0.1f * s, cx + 1.1f * s, cy + 1.1f * s), s * 0.3f, s * 0.3f, p)
                c.drawLine(cx - 0.6f * s, cy - 0.6f * s, cx - 0.5f * s, cy - 0.6f * s, p)
                c.drawLine(cx - 0.6f * s, cy + 0.6f * s, cx - 0.5f * s, cy + 0.6f * s, p)
            }
            I_HIST -> {
                c.drawCircle(cx, cy, 1.05f * s, p)
                c.drawLine(cx, cy - 0.6f * s, cx, cy, p)
                c.drawLine(cx, cy, cx + 0.45f * s, cy + 0.3f * s, p)
            }
            I_UNDER -> {
                // hat and glasses
                c.drawLine(cx - 1.1f * s, cy - 0.25f * s, cx + 1.1f * s, cy - 0.25f * s, p)
                path.reset()
                path.moveTo(cx - 0.65f * s, cy - 0.25f * s)
                path.lineTo(cx - 0.4f * s, cy - 1.0f * s)
                path.lineTo(cx + 0.4f * s, cy - 1.0f * s)
                path.lineTo(cx + 0.65f * s, cy - 0.25f * s)
                c.drawPath(path, p)
                c.drawCircle(cx - 0.55f * s, cy + 0.6f * s, 0.4f * s, p)
                c.drawCircle(cx + 0.55f * s, cy + 0.6f * s, 0.4f * s, p)
                c.drawLine(cx - 0.15f * s, cy + 0.6f * s, cx + 0.15f * s, cy + 0.6f * s, p)
            }
        }
    }
}

/** Thin page-loading line with a soft glow under it. It moves smoothly and fades away when the page is done. */
private class LoadBar(ctx: Context) : View(ctx) {
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val glow = Paint(Paint.ANTI_ALIAS_FLAG)
    private val d = ctx.resources.displayMetrics.density
    private var col = Color.WHITE
    private var frac = 0f
    private var anim: ValueAnimator? = null

    init {
        alpha = 0f
    }

    fun tint(c: Int) {
        col = c
        rebuild()
        invalidate()
    }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        rebuild()
    }

    private fun rebuild() {
        if (width <= 0 || height <= 0) return
        fill.shader = LinearGradient(
            0f, 0f, width.toFloat(), 0f, withAlpha(col, 0.25f), col, Shader.TileMode.CLAMP
        )
        glow.shader = LinearGradient(
            0f, 0f, 0f, height.toFloat(), withAlpha(col, 0.40f), withAlpha(col, 0f), Shader.TileMode.CLAMP
        )
    }

    fun progress(pct: Int) {
        val target = (pct / 100f).coerceIn(0f, 1f)
        if (target < frac) {            // a new page started
            anim?.cancel()
            frac = 0f
        }
        if (target < 1f && alpha < 1f) {
            animate().cancel()
            alpha = 1f
        }
        anim?.cancel()
        val a = ValueAnimator.ofFloat(frac, target)
        a.duration = 320L
        a.interpolator = DecelerateInterpolator()
        a.addUpdateListener {
            frac = it.animatedValue as Float
            invalidate()
        }
        a.addListener(object : AnimatorListenerAdapter() {
            var cancelled = false
            override fun onAnimationCancel(an: Animator) {
                cancelled = true
            }

            override fun onAnimationEnd(an: Animator) {
                if (!cancelled && target >= 1f) {
                    animate().alpha(0f).setStartDelay(120).setDuration(260).start()
                }
            }
        })
        anim = a
        a.start()
    }

    override fun onDraw(c: Canvas) {
        val w = width * frac
        if (w <= 0f) return
        c.drawRect(0f, 0f, w, height.toFloat(), glow)
        c.drawRect(0f, 0f, w, d * 2f, fill)
    }
}

/** A ring with a short bright arc that turns while a page is loading. */
private class Spinner(ctx: Context) : View(ctx) {
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG)
    private val arc = Paint(Paint.ANTI_ALIAS_FLAG)
    private val box = RectF()
    private val d = ctx.resources.displayMetrics.density
    private var ang = 0f
    private var anim: ValueAnimator? = null

    init {
        ring.style = Paint.Style.STROKE
        arc.style = Paint.Style.STROKE
        arc.strokeCap = Paint.Cap.ROUND
    }

    fun tint(c: Int, line: Int) {
        arc.color = c
        ring.color = line
        invalidate()
    }

    fun start() {
        if (anim != null) return
        val a = ValueAnimator.ofFloat(0f, 360f)
        a.duration = 900L
        a.interpolator = LinearInterpolator()
        a.repeatCount = ValueAnimator.INFINITE
        a.addUpdateListener {
            ang = it.animatedValue as Float
            invalidate()
        }
        anim = a
        a.start()
    }

    fun stop() {
        anim?.cancel()
        anim = null
    }

    override fun onDetachedFromWindow() {
        stop()
        super.onDetachedFromWindow()
    }

    override fun onDraw(c: Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val r = min(width, height) / 2f - d * 20f
        if (r <= 0f) return
        ring.strokeWidth = d * 2.5f
        arc.strokeWidth = d * 2.5f
        box.set(cx - r, cy - r, cx + r, cy + r)
        c.drawCircle(cx, cy, r, ring)
        c.drawArc(box, ang, 100f, false, arc)
    }
}

/** A ScrollView that never grows taller than the given height (used for the list of found videos). */
/**
 * A small physical spring (no extra library). When the target moves while it is still moving, the speed is kept,
 * so an interrupted motion bends smoothly instead of jerking. A finger speed (px/s) can be passed in to carry on that motion.
 */
private class Spr(
    private var stiffness: Float,
    private var damping: Float,
    private val rest: Float,
    private val onValue: (Float) -> Unit
) {
    var value = 0f
        private set
    var target = 0f
        private set
    var onRest: (() -> Unit)? = null
    private var vel = 0f
    private var running = false
    private var last = 0L
    private val frame = Choreographer.FrameCallback { t -> step(t) }

    fun tune(k: Float, d: Float) {
        stiffness = k
        damping = d
    }

    /** Jumps to v with no motion (for example while a finger is dragging). */
    fun snap(v: Float) {
        stop()
        value = v
        target = v
        vel = 0f
        onValue(v)
    }

    fun to(t: Float, v0: Float? = null) {
        target = t
        if (v0 != null) vel = v0
        if (!running) {
            running = true
            last = 0L
            Choreographer.getInstance().postFrameCallback(frame)
        }
    }

    fun stop() {
        if (running) {
            running = false
            Choreographer.getInstance().removeFrameCallback(frame)
        }
    }

    private fun step(t: Long) {
        if (!running) return
        val dt = if (last == 0L) 0.016f else ((t - last) / 1_000_000_000f).coerceIn(0.001f, 0.034f)
        last = t
        var left = dt
        while (left > 0f) {
            val h = min(left, 0.004f)
            vel += (-stiffness * (value - target) - damping * vel) * h
            value += vel * h
            left -= h
        }
        if (abs(value - target) < rest && abs(vel) < rest * 12f) {
            value = target
            vel = 0f
            running = false
            onValue(value)
            onRest?.invoke()
            return
        }
        onValue(value)
        Choreographer.getInstance().postFrameCallback(frame)
    }
}

private class MaxScroll(ctx: Context, private val maxH: () -> Int) : ScrollView(ctx) {
    override fun onMeasure(w: Int, h: Int) {
        super.onMeasure(w, MeasureSpec.makeMeasureSpec(maxH(), MeasureSpec.AT_MOST))
    }
}

/** One tab as shown on the tab wheel. */
private class WheelCard(val title: String, val host: String, val home: Boolean, val thumb: Bitmap?)

/** One box of the page picture that flies out to the left. */
private class WheelTile(
    val x: Float, val y: Float, val w: Float, val h: Float,
    val delay: Float, val dx: Float, val dy: Float, val rot: Float
)

/**
 * The animated tab switcher (full screen).
 * 1) the "+" button flies up-right out of the screen, the page (a picture of it) breaks into boxes that fly out to the left;
 * 2) the button comes back from the right as the Onair logo and brings the tabs with it;
 * 3) the tabs sit on a circle around the logo. Drag up/down to turn the circle, tap a tab to open it, tap x to close it.
 * The background is the same soft glow, waves and stars as the home page (without the big logo).
 */
@SuppressLint("ClickableViewAccessibility")
private class TabWheel(
    ctx: Context,
    private val shot: Bitmap?,          // picture of the whole browser screen (taken at shotScale)
    private val shotScale: Float,
    private val icon: Bitmap?,          // picture of the "+" button
    private val iconX: Float,           // centre of the "+" button on screen
    private val iconY: Float,
    private val light: Boolean,
    private val accent: Int,
    private val txt: Int,
    private val sub: Int,
    base: Int,
    amb1: Int,
    amb2: Int,
    private val label: String,
    private val cards: ArrayList<WheelCard>,
    startIndex: Int,
    private val onPick: (Int) -> Unit,   // a tab was chosen
    private val onShut: (Int) -> Unit,   // a tab was closed (already removed from the wheel)
    private val onLast: () -> Unit,      // the only tab was closed
    private val onIntro: (Float) -> Unit // 0..1: lets the owner fade its bottom buttons in and out
) : View(ctx) {

    private val d = ctx.resources.displayMetrics.density
    private val sp = ctx.resources.displayMetrics.scaledDensity
    private val amb = Ambient(base, amb1, amb2)
    private val glass = GlassDrawable(d, 18f * d, light, 0, 0, 0f, false, true)
    private val ov = OvershootInterpolator(1.15f)
    private val t0 = SystemClock.uptimeMillis()
    private val wc = if (light) 0x000000 else 0xFFFFFF     // light edges of the glass
    private val sc0 = if (light) 0xFFFFFF else 0x000000    // shaded side of the glass

    // shaders are drawn in "unit" space (the canvas is moved and scaled before drawing)
    private val glowShader = RadialGradient(
        0f, 0f, 1f,
        intArrayOf(withAlpha(accent, 0.17f), withAlpha(accent, 0.06f), withAlpha(accent, 0f)),
        floatArrayOf(0f, 0.55f, 1f), Shader.TileMode.CLAMP
    )
    private val haloShader = RadialGradient(
        0f, 0f, 2.4f,
        intArrayOf(withAlpha(accent, 0.38f), withAlpha(accent, 0.10f), withAlpha(accent, 0f)),
        floatArrayOf(0f, 0.45f, 1f), Shader.TileMode.CLAMP
    )
    private val orbShader = RadialGradient(
        -0.4f, -0.52f, 2.07f,
        intArrayOf(withAlpha(wc, 0.30f), withAlpha(wc, 0.07f), withAlpha(sc0, 0.40f)),
        floatArrayOf(0f, 0.36f, 0.72f), Shader.TileMode.CLAMP
    )
    private val orbShader2 = RadialGradient(
        0.44f, 0.68f, 2.2f,
        intArrayOf(withAlpha(accent, 0.24f), withAlpha(accent, 0f)),
        floatArrayOf(0f, 0.56f), Shader.TileMode.CLAMP
    )
    private val rimShader = SweepGradient(
        0f, 0f,
        intArrayOf(
            withAlpha(accent, 0f), withAlpha(accent, 0.95f), withAlpha(accent, 0f),
            withAlpha(accent, 0f), withAlpha(accent, 0.55f), withAlpha(accent, 0f)
        ),
        floatArrayOf(0f, 0.10f, 0.28f, 0.58f, 0.76f, 1f)
    )
    private val hlShader = LinearGradient(
        0f, -0.82f, 0f, -0.38f, withAlpha(wc, 0.6f), withAlpha(wc, 0f), Shader.TileMode.CLAMP
    )

    private val pBmp = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val pFill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val pGlow = Paint(Paint.ANTI_ALIAS_FLAG).apply { shader = glowShader }
    private val pLine = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val pWave = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val pTxt = Paint(Paint.ANTI_ALIAS_FLAG)

    private val starX = floatArrayOf(0.12f, 0.78f, 0.40f, 0.90f, 0.08f, 0.62f, 0.28f, 0.84f)
    private val starY = floatArrayOf(0.58f, 0.64f, 0.72f, 0.80f, 0.86f, 0.92f, 0.96f, 0.48f)

    private var vw = 0f
    private var vh = 0f
    private var cx = 0f        // centre of the logo (and of the circle) when everything has settled
    private var cy = 0f
    private var rad = 0f       // radius of the circle the tabs sit on
    private var cw = 0f        // tab card size
    private var ch = 0f
    private var lr = 0f        // logo radius
    private var step = 0.5f    // angle between two neighbouring tabs (radians)
    private var exX = 0f       // where the "+" button leaves the screen (and the logo comes back from)
    private var exY = 0f
    private var scrim: Shader? = null
    private var waveShader: Shader? = null
    private val cardPath = Path()
    private val w1 = Path()
    private val w2 = Path()
    private val w3 = Path()
    private val tiles = ArrayList<WheelTile>()
    private val srcR = Rect()
    private val dstR = RectF()
    private val hlR = RectF(-0.7f, -0.82f, -0.02f, -0.38f)
    private val tmp = FloatArray(6)   // x, y, scale, alpha, rotation (deg), focus
    private var order = IntArray(0)

    private var prog = 0f             // intro progress 0..1
    private var scroll = startIndex.coerceIn(0, max(0, cards.size - 1)).toFloat()
    private var rm = -1               // tab that is being closed (shrinks away)
    private var rmK = 1f
    private var leaving = false
    private var alive = false
    private var lgX = 0f
    private var lgY = 0f
    private var intro: ValueAnimator? = null
    private var scrollAnim: ValueAnimator? = null

    private var downY = 0f
    private var lastY = 0f
    private var dragging = false
    private var vt: VelocityTracker? = null
    private val slop = ViewConfiguration.get(ctx).scaledTouchSlop
    private val maxFling = ViewConfiguration.get(ctx).scaledMaximumFlingVelocity.toFloat()

    // ------------------------------------------------------------ helpers

    private fun seg(a: Float, b: Float, v: Float): Float = ((v - a) / (b - a)).coerceIn(0f, 1f)

    private fun easeOut(t: Float): Float {
        val u = 1f - t
        return 1f - u * u * u
    }

    private fun posOf(i: Int): Float = i - (if (rm in 0 until i) (1f - rmK) else 0f)

    private fun fit(s: String, maxW: Float, p: Paint): String {
        if (s.isEmpty()) return s
        val n = p.breakText(s, true, maxW, null)
        return if (n >= s.length) s else s.substring(0, max(0, n - 1)) + "\u2026"
    }

    // ------------------------------------------------------------ lifecycle

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        alive = true
        if (intro == null) {
            val a = ValueAnimator.ofFloat(0f, 1f)
            a.duration = 1700L
            a.interpolator = LinearInterpolator()
            a.addUpdateListener {
                prog = it.animatedValue as Float
                onIntro(seg(0.74f, 1f, prog))
                invalidate()
            }
            intro = a
            a.start()
        }
    }

    override fun onDetachedFromWindow() {
        alive = false
        intro?.cancel()
        scrollAnim?.cancel()
        super.onDetachedFromWindow()
    }

    /** Fades the switcher away, then calls done. */
    fun leave(done: () -> Unit) {
        if (leaving) return
        leaving = true
        scrollAnim?.cancel()
        intro?.cancel()
        prog = 1f
        val a = ValueAnimator.ofFloat(1f, 0f)
        a.duration = 240L
        a.interpolator = DecelerateInterpolator()
        a.addUpdateListener {
            val v = it.animatedValue as Float
            alpha = v
            onIntro(v)
        }
        a.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(an: Animator) {
                done()
            }
        })
        a.start()
    }

    /** Lets go of the big pictures. Call after the view was removed. */
    fun free() {
        alive = false
        intro?.cancel()
        scrollAnim?.cancel()
        try { shot?.recycle() } catch (_: Throwable) {}
        try { icon?.recycle() } catch (_: Throwable) {}
    }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        vw = w.toFloat()
        vh = h.toFloat()
        amb.setBounds(0, 0, w, h)
        cw = min(vw * 0.5f, 230f * d)
        ch = 92f * d
        rad = vw * 0.47f
        cx = vw * 0.2f
        cy = vh * 0.46f
        lr = min(vw * 0.13f, 62f * d)
        step = (ch * 1.14f) / rad
        glass.setBounds(0, 0, cw.toInt(), ch.toInt())
        cardPath.reset()
        cardPath.addRoundRect(RectF(0f, 0f, cw, ch), 18f * d, 18f * d, Path.Direction.CW)
        scrim = LinearGradient(0f, ch * 0.35f, 0f, ch, 0x00000000, 0xB8000000.toInt(), Shader.TileMode.CLAMP)
        // the "+" button leaves along this line (up and to the right) and the logo returns from the same place
        val len = Math.hypot(98.0, 165.0).toFloat()
        val ux = 98f / len
        val uy = -165f / len
        val need = (iconY + lr * 2.5f) / -uy
        exX = iconX + ux * need
        exY = iconY + uy * need
        lgX = exX
        lgY = exY
        waveShader = LinearGradient(
            0f, 0f, vw, 0f,
            intArrayOf(withAlpha(accent, 0f), withAlpha(accent, 0.5f), withAlpha(accent, 0f)),
            floatArrayOf(0f, 0.55f, 1f), Shader.TileMode.CLAMP
        )
        val top = vh * 0.46f
        val sx = vw / 360f
        val sy = vh * 0.54f / 350f
        w1.reset()
        w1.moveTo(-20f * sx, top + 255f * sy)
        w1.cubicTo(70f * sx, top + 180f * sy, 190f * sx, top + 215f * sy, 380f * sx, top + 125f * sy)
        w2.reset()
        w2.moveTo(-20f * sx, top + 325f * sy)
        w2.cubicTo(100f * sx, top + 265f * sy, 240f * sx, top + 305f * sy, 380f * sx, top + 230f * sy)
        w3.reset()
        w3.moveTo(-10f * sx, top + 140f * sy)
        w3.cubicTo(90f * sx, top + 100f * sy, 230f * sx, top + 130f * sy, 380f * sx, top + 55f * sy)
        buildTiles()
    }

    private fun buildTiles() {
        tiles.clear()
        val r = java.util.Random(System.nanoTime())
        var y = 0f
        while (y < vh - 1f) {
            var rh = vh * (0.07f + r.nextFloat() * 0.09f)
            if (vh - (y + rh) < vh * 0.06f) rh = vh - y
            var x = 0f
            while (x < vw - 1f) {
                var w = vw * (0.28f + r.nextFloat() * 0.32f)
                if (vw - (x + w) < vw * 0.22f) w = vw - x
                tiles.add(
                    WheelTile(
                        x, y, w, rh,
                        r.nextFloat() * 0.14f,
                        -(x + w + vw * (0.1f + r.nextFloat() * 0.7f)),
                        (r.nextFloat() - 0.5f) * vh * 0.35f,
                        (r.nextFloat() - 0.5f) * 50f
                    )
                )
                x += w
            }
            y += rh
        }
    }

    // ------------------------------------------------------------ drawing

    override fun onDraw(c: Canvas) {
        if (vw <= 0f) return
        val now = (SystemClock.uptimeMillis() - t0) / 1000f
        val kl = seg(0.36f, 0.80f, prog)
        val e = ov.getInterpolation(kl)
        lgX = exX + (cx - exX) * e
        lgY = exY + (cy - exY) * e - sin(Math.PI.toFloat() * kl) * vh * 0.05f
        amb.draw(c)
        drawBackdrop(c, now)
        drawLabel(c)
        drawTabs(c)
        if (kl > 0f) drawLogo(c, lgX, lgY, 0.42f + 0.58f * easeOut(kl), min(1f, kl * 5f), now)
        drawTiles(c)
        drawIcon(c)
        if (alive) postInvalidateOnAnimation()
    }

    private fun wave(
        c: Canvas, p: Path, wd: Float, ph: Float,
        ax: Float, ay: Float, bx: Float, by: Float, a0: Float, a1: Float
    ) {
        val o = (sin(ph) + 1f) / 2f
        c.save()
        c.translate((ax + (bx - ax) * o) * d, (ay + (by - ay) * o) * d)
        val al = a0 + (a1 - a0) * o
        pWave.shader = waveShader
        pWave.strokeWidth = wd * 2.4f * d
        pWave.alpha = (al * 70f).toInt()
        c.drawPath(p, pWave)
        pWave.strokeWidth = wd * d
        pWave.alpha = (al * 255f).toInt()
        c.drawPath(p, pWave)
        c.restore()
    }

    /** The home page background: soft glows, three slow waves and twinkling stars (no logo). */
    private fun drawBackdrop(c: Canvas, now: Float) {
        pGlow.alpha = 255
        c.save()
        c.translate(vw * 0.5f + sin(now * 0.4f) * vw * 0.05f, vh * 0.84f - sin(now * 0.4f) * vh * 0.03f)
        c.scale(vw * 0.65f, vh * 0.24f)
        c.drawCircle(0f, 0f, 1f, pGlow)
        c.restore()
        pGlow.alpha = 180
        c.save()
        c.translate(vw * 0.85f - sin(now * 0.3f) * vw * 0.06f, vh * 0.61f + sin(now * 0.3f) * vh * 0.03f)
        c.scale(vw * 0.45f, vh * 0.15f)
        c.drawCircle(0f, 0f, 1f, pGlow)
        c.restore()
        wave(c, w1, 12f, now * 0.24f, 8f, -4f, -12f, 10f, 0.55f, 1f)
        wave(c, w2, 7f, now * 0.185f, -10f, 6f, 12f, -8f, 0.9f, 0.45f)
        wave(c, w3, 3f, now * 0.285f, 0f, 8f, -8f, -10f, 0.3f, 0.85f)
        pFill.shader = null
        for (i in starX.indices) {
            val tw = (sin(now * 1.85f + i * 0.9f) + 1f) / 2f
            pFill.color = withAlpha(accent, 0.15f + 0.85f * tw)
            c.drawCircle(vw * starX[i], vh * starY[i], d * 1.2f, pFill)
        }
    }

    private fun drawLabel(c: Canvas) {
        val a = seg(0.74f, 1f, prog)
        if (a <= 0f) return
        pTxt.typeface = Typeface.DEFAULT_BOLD
        pTxt.textSize = 22f * sp
        pTxt.color = withAlpha(txt, a)
        c.drawText(label + "  \u00B7  " + cards.size, 24f * d, 56f * d, pTxt)
    }

    /** Position, size, opacity, tilt and "how much in focus" of tab i. False when it is not visible. */
    private fun pose(i: Int, lx: Float, ly: Float, out: FloatArray): Boolean {
        val off = posOf(i) - scroll
        val ang = off * step
        val aa = Math.abs(ang)
        if (aa > 1.75f) return false
        val ki = seg(0.46f + 0.03f * min(Math.abs(off), 4f), 1f, prog)
        if (ki <= 0f) return false
        val grow = ov.getInterpolation(ki)
        val th = ang + (1f - easeOut(ki)) * 0.9f
        val r = rad * grow
        var sc = (1f - 0.25f * min(1f, aa / 1.57f)) * (0.55f + 0.45f * min(1f, ki * 1.6f))
        var al = min(1f, ki * 3f) * (1f - seg(0.78f, 1.75f, aa))
        if (i == rm) {
            sc *= rmK
            al *= rmK
        }
        val f = 1f - min(1f, Math.abs(off))
        out[0] = lx + r * cos(th)
        out[1] = ly + r * sin(th)
        out[2] = sc
        out[3] = al
        out[4] = th * 0.30f * 57.29578f
        out[5] = f * f * (3f - 2f * f)
        return al > 0.01f
    }

    private fun drawTabs(c: Canvas) {
        if (prog < 0.46f || cards.isEmpty()) return
        val n = cards.size
        if (order.size != n) order = IntArray(n)
        for (i in 0 until n) order[i] = i
        // far tabs first, the one in focus on top
        for (a in 1 until n) {
            val v = order[a]
            val kv = Math.abs(posOf(v) - scroll)
            var b = a - 1
            while (b >= 0 && Math.abs(posOf(order[b]) - scroll) < kv) {
                order[b + 1] = order[b]
                b--
            }
            order[b + 1] = v
        }
        for (a in 0 until n) {
            val i = order[a]
            if (!pose(i, lgX, lgY, tmp)) continue
            c.save()
            c.translate(tmp[0], tmp[1])
            c.rotate(tmp[4])
            c.scale(tmp[2], tmp[2])
            drawCard(c, cards[i], tmp[3], tmp[5])
            c.restore()
        }
    }

    private fun drawCard(c: Canvas, k: WheelCard, al: Float, focus: Float) {
        c.save()
        c.translate(-cw / 2f, -ch / 2f)
        val layer = al < 0.98f
        if (layer) c.saveLayerAlpha(0f, 0f, cw, ch, (al * 255f).toInt().coerceIn(0, 255))
        glass.draw(c)
        c.save()
        c.clipPath(cardPath)
        val th = k.thumb
        val onImg = th != null && !th.isRecycled
        if (th != null && onImg) {
            val sw = th.width
            val sh = min(th.height.toFloat(), sw * ch / cw).toInt().coerceAtLeast(1)
            srcR.set(0, 0, sw, sh)
            dstR.set(0f, 0f, cw, ch)
            pBmp.alpha = 235
            c.drawBitmap(th, srcR, dstR, pBmp)
            pBmp.alpha = 255
            pFill.shader = scrim
            c.drawRect(0f, ch * 0.35f, cw, ch, pFill)
            pFill.shader = null
        } else if (k.home) {
            pLine.shader = null
            pLine.color = withAlpha(accent, 0.92f)
            pLine.strokeWidth = 4f * d
            c.drawCircle(cw / 2f, ch * 0.34f, 12f * d, pLine)
        } else {
            pTxt.typeface = Typeface.DEFAULT_BOLD
            pTxt.textSize = 26f * sp
            pTxt.color = accent
            val ch0 = Character.toUpperCase(k.host.firstOrNull() ?: 'W').toString()
            c.drawText(ch0, cw / 2f - pTxt.measureText(ch0) / 2f, ch * 0.5f, pTxt)
        }
        pTxt.typeface = Typeface.DEFAULT_BOLD
        pTxt.textSize = 13f * sp
        pTxt.color = if (onImg) 0xFFFFFFFF.toInt() else txt
        c.drawText(fit(k.title, cw - 28f * d, pTxt), 12f * d, ch - 28f * d, pTxt)
        pTxt.typeface = Typeface.DEFAULT
        pTxt.textSize = 11f * sp
        pTxt.color = if (onImg) 0xCCFFFFFF.toInt() else sub
        c.drawText(fit(k.host, cw - 28f * d, pTxt), 12f * d, ch - 11f * d, pTxt)
        c.restore()
        if (focus > 0.02f) {
            pLine.shader = null
            pLine.color = withAlpha(accent, 0.9f * focus)
            pLine.strokeWidth = 1.6f * d
            c.drawPath(cardPath, pLine)
        }
        // close (x) button
        val bx = cw - 18f * d
        val by = 18f * d
        pFill.shader = null
        pFill.color = 0x73000000
        c.drawCircle(bx, by, 11f * d, pFill)
        pLine.shader = null
        pLine.color = 0xFFFFFFFF.toInt()
        pLine.strokeWidth = 1.6f * d
        val q = 3.6f * d
        c.drawLine(bx - q, by - q, bx + q, by + q, pLine)
        c.drawLine(bx + q, by - q, bx - q, by + q, pLine)
        if (layer) c.restore()
        c.restore()
    }

    /** The Onair logo: a glass ball with a ring, a slowly turning bright edge and a soft glow. */
    private fun drawLogo(c: Canvas, x: Float, y: Float, s: Float, a: Float, now: Float) {
        val r = lr * s
        if (r <= 1f) return
        val bob = sin(now * 1.05f) * 4f * d * seg(0.8f, 1f, prog)
        val a255 = (a * 255f).toInt().coerceIn(0, 255)
        c.save()
        c.translate(x, y + bob)
        c.scale(r, r)
        pFill.shader = haloShader
        pFill.alpha = a255
        c.drawCircle(0f, 0f, 2.4f, pFill)
        pFill.shader = orbShader
        pFill.alpha = a255
        c.drawCircle(0f, 0f, 1f, pFill)
        pFill.shader = orbShader2
        pFill.alpha = a255
        c.drawCircle(0f, 0f, 1f, pFill)
        pFill.shader = null
        pFill.alpha = 255
        pLine.shader = null
        pLine.color = withAlpha(wc, 0.24f * a)
        pLine.strokeWidth = d / r
        c.drawCircle(0f, 0f, 1f, pLine)
        c.save()
        c.rotate(now * 35f)
        pLine.shader = rimShader
        pLine.alpha = a255
        pLine.strokeWidth = 0.035f
        c.drawCircle(0f, 0f, 0.985f, pLine)
        pLine.shader = null
        c.restore()
        val pul = 1f + 0.04f * sin(now * 1.5f)
        pLine.color = withAlpha(accent, 0.22f * a)
        pLine.strokeWidth = 0.27f * pul
        c.drawCircle(0f, 0f, 0.363f * pul, pLine)
        pLine.color = withAlpha(accent, 0.92f * a)
        pLine.strokeWidth = 0.145f * pul
        c.drawCircle(0f, 0f, 0.363f * pul, pLine)
        c.save()
        c.rotate(-28f, -0.36f, -0.6f)
        pFill.shader = hlShader
        pFill.alpha = a255
        c.drawOval(hlR, pFill)
        pFill.shader = null
        pFill.alpha = 255
        c.restore()
        c.restore()
    }

    /** The old page, broken into boxes that fly out to the left. */
    private fun drawTiles(c: Canvas) {
        val sb = shot ?: return
        if (sb.isRecycled) return
        for (t in tiles) {
            val k = seg(t.delay, t.delay + 0.26f, prog)
            if (k >= 1f) continue
            val e = k * k
            val fade = 1f - seg(0.65f, 1f, k)
            val mx = t.x + t.w / 2f
            val my = t.y + t.h / 2f
            // speed trail: the faster the box flies, the longer the streaks and the blurred copies behind it
            val trail = min(e, 0.3f * k)
            val fast = trail > 0.01f
            if (fast && fade > 0.02f) drawStreaks(c, t, mx, my, e, trail, min(1f, k * 3f) * fade)
            srcR.set(
                Math.round(t.x * shotScale).coerceIn(0, sb.width - 1),
                Math.round(t.y * shotScale).coerceIn(0, sb.height - 1),
                Math.round((t.x + t.w) * shotScale).coerceIn(1, sb.width),
                Math.round((t.y + t.h) * shotScale).coerceIn(1, sb.height)
            )
            dstR.set(-t.w / 2f - 0.5f, -t.h / 2f - 0.5f, t.w / 2f + 0.5f, t.h / 2f + 0.5f)
            for (g in (if (fast) 3 else 0) downTo 0) {
                val ee = e - trail * g / 3f
                val sc = 1f - 0.22f * ee
                c.save()
                c.translate(mx + t.dx * ee, my + t.dy * ee)
                c.rotate(t.rot * ee)
                c.scale(sc, sc)
                pBmp.alpha = (255f * fade * (if (g == 0) 1f else 0.22f / g)).toInt()
                c.drawBitmap(sb, srcR, dstR, pBmp)
                if (g == 0 && ee > 0.01f) {
                    pLine.shader = null
                    pLine.color = withAlpha(txt, 0.16f * min(1f, ee * 4f))
                    pLine.strokeWidth = d
                    c.drawRect(dstR, pLine)
                }
                c.restore()
            }
        }
        pBmp.alpha = 255
    }

    /** Thin glowing speed lines behind a flying box. They start strong at the box and fade out behind it. */
    private fun drawStreaks(c: Canvas, t: WheelTile, mx: Float, my: Float, e: Float, trail: Float, a0: Float) {
        val n = 4
        for (li in 0 until 3) {
            val oy = t.h * (-0.30f + 0.31f * li)
            val len = trail * (1f - 0.35f * li)
            for (j in 0 until n) {
                val e1 = e - len * j / n
                val e2 = e - len * (j + 1) / n
                val al = a0 * (1f - j.toFloat() / n)
                val x1 = mx + t.dx * e1
                val y1 = my + oy + t.dy * e1
                val x2 = mx + t.dx * e2
                val y2 = my + oy + t.dy * e2
                pLine.shader = null
                pLine.strokeWidth = 3.4f * d
                pLine.color = withAlpha(accent, 0.20f * al)
                c.drawLine(x1, y1, x2, y2, pLine)
                pLine.strokeWidth = d
                pLine.color = withAlpha(wc, 0.55f * al)
                c.drawLine(x1, y1, x2, y2, pLine)
            }
        }
    }

    /** The "+" button (with its number) leaving up and to the right, with a short trail. */
    private fun drawIcon(c: Canvas) {
        val ic = icon ?: return
        if (ic.isRecycled) return
        val k = seg(0f, 0.3f, prog)
        if (k >= 1f) return
        val e = k * k
        for (g in 3 downTo 0) {
            val ee = e - g * 0.035f
            if (ee < 0f) continue
            val x = iconX + (exX - iconX) * ee
            val y = iconY + (exY - iconY) * ee
            val s = 1f - 0.25f * ee
            pBmp.alpha = (255f * (if (g == 0) 1f else 0.22f / g)).toInt()
            c.save()
            c.translate(x, y)
            c.scale(s, s)
            c.drawBitmap(ic, -ic.width / 2f, -ic.height / 2f, pBmp)
            c.restore()
        }
        pBmp.alpha = 255
    }

    // ------------------------------------------------------------ touch: turn the circle, tap, close

    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (prog < 0.85f || leaving) return true
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downY = e.y
                lastY = e.y
                dragging = false
                scrollAnim?.cancel()
                vt?.recycle()
                vt = VelocityTracker.obtain()
                vt?.addMovement(e)
            }
            MotionEvent.ACTION_MOVE -> {
                vt?.addMovement(e)
                if (!dragging && Math.abs(e.y - downY) > slop) {
                    dragging = true
                    parent?.requestDisallowInterceptTouchEvent(true)
                }
                if (dragging) {
                    val dy = e.y - lastY
                    lastY = e.y
                    val before = Math.round(scroll)
                    val raw = -dy / (rad * step)
                    val over = scroll < 0f || scroll > (cards.size - 1).toFloat()
                    scroll += if (over) raw * 0.35f else raw
                    scroll = scroll.coerceIn(-0.45f, (cards.size - 1) + 0.45f)
                    if (Math.round(scroll) != before) buzz(this)
                    invalidate()
                }
            }
            MotionEvent.ACTION_UP -> {
                vt?.addMovement(e)
                if (dragging) {
                    var vy = 0f
                    val v = vt
                    if (v != null) {
                        v.computeCurrentVelocity(1000, maxFling)
                        vy = v.yVelocity
                    }
                    settle(vy)
                } else {
                    tap(e.x, e.y)
                }
                vt?.recycle()
                vt = null
            }
            MotionEvent.ACTION_CANCEL -> {
                if (dragging) settle(0f)
                vt?.recycle()
                vt = null
            }
        }
        return true
    }

    private fun animScroll(to: Float, ms: Long, ip: android.animation.TimeInterpolator) {
        scrollAnim?.cancel()
        val a = ValueAnimator.ofFloat(scroll, to)
        a.duration = ms
        a.interpolator = ip
        a.addUpdateListener {
            scroll = it.animatedValue as Float
            invalidate()
        }
        scrollAnim = a
        a.start()
    }

    /** After a swipe: glide to the nearest tab (a fast swipe goes further). */
    private fun settle(vy: Float) {
        val n = cards.size
        if (n == 0) return
        val proj = scroll - vy / (rad * step) * 0.22f
        val tgt = Math.round(proj).coerceIn(0, n - 1).toFloat()
        val dist = Math.abs(tgt - scroll)
        val ms = (260f + 90f * min(dist, 4f)).toLong()
        animScroll(tgt, ms, if (dist > 0.4f) DecelerateInterpolator(1.6f) else OvershootInterpolator(1.4f))
    }

    private fun tap(x: Float, y: Float) {
        var best = -1
        var bestD = 9f
        var bx = 0f
        var by = 0f
        for (i in 0 until cards.size) {
            if (i == rm) continue
            if (!pose(i, cx, cy, tmp) || tmp[3] < 0.3f) continue
            val th = Math.toRadians(tmp[4].toDouble())
            val co = Math.cos(th).toFloat()
            val si = Math.sin(th).toFloat()
            val dx = x - tmp[0]
            val dy = y - tmp[1]
            val lx = (dx * co + dy * si) / tmp[2]
            val ly = (-dx * si + dy * co) / tmp[2]
            if (Math.abs(lx) <= cw / 2f && Math.abs(ly) <= ch / 2f) {
                val dist = Math.abs(posOf(i) - scroll)
                if (dist < bestD) {
                    bestD = dist
                    best = i
                    bx = lx + cw / 2f
                    by = ly + ch / 2f
                }
            }
        }
        if (best < 0) return
        val hitX = Math.hypot((bx - (cw - 18f * d)).toDouble(), (by - 18f * d).toDouble()) <= 22f * d
        if (hitX) shut(best) else onPick(best)
    }

    private fun shut(i: Int) {
        if (cards.size <= 1) {
            onLast()
            return
        }
        if (rm >= 0) return
        rm = i
        rmK = 1f
        val a = ValueAnimator.ofFloat(1f, 0f)
        a.duration = 240L
        a.interpolator = DecelerateInterpolator()
        a.addUpdateListener {
            rmK = it.animatedValue as Float
            invalidate()
        }
        a.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(an: Animator) {
                finishShut()
            }
        })
        a.start()
    }

    private fun finishShut() {
        val i = rm
        if (i < 0) return
        cards.removeAt(i)
        rm = -1
        rmK = 1f
        onShut(i)
        val last = (cards.size - 1).toFloat()
        if (scroll > last) animScroll(last, 220L, DecelerateInterpolator())
        invalidate()
    }
}

/**
 * The in-app browser. It sits on top of the app, opens any website, notices the video links that page uses
 * (HLS .m3u8, .mp4 ...) and offers them in a list, with the real quality (resolution) when it is known.
 * Tapping one plays it in the Onair player.
 * Colours, light/dark mode and language follow the app (see configure()).
 */
@SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
class BrowserOverlay(
    private val ctx: Context,
    private val ua: String,
    private val onPlay: (String, String, String, String) -> Unit,
    private val onClose: () -> Unit,
    private val onMedia: (Boolean, String) -> Unit = { _, _ -> },
    private val onVerify: () -> Unit = {},
    private val onHuman: (Boolean) -> Unit = {}
) : FrameLayout(ctx) {

    private class Hit(val url: String, var kind: String, var ref: String, var title: String) {
        val dims = ArrayList<Pair<Int, Int>>()   // real sizes (width, height) that were seen for this video
        var probed = false
        var shown = ""                           // address to show / copy / share when the file came from inside the page (blob:)
        var ext = ""                             // file type, when the download was not a video (pdf, zip ...)
    }

    private val hits = ArrayList<Hit>()

    /** One browser tab. Only the open tab has a live page; the others keep their saved state. */
    private class PageTab {
        var url = ""
        var title = ""
        var state: Bundle? = null
        var thumb: Bitmap? = null   // small picture of the page, shown on the tab wheel
        var incog = false           // an Undercover tab
        val hits = ArrayList<Hit>()
    }

    private val tabs = ArrayList<PageTab>().apply { add(PageTab()) }
    private var cur = 0
    private var introHome = true     // only the very first home page (before anything was opened) has no bottom bar
    private var errorUrl: String? = null   // set while the "page could not be opened" screen is showing
    private var errorLoading = false       // true while that screen itself is being loaded

    /** Back button: from the error screen, skip the failed page's entries and go to the page before it. */
    private fun goBackSmart() {
        val bad = errorUrl
        if (hideAddressBar) {
            // Show section: going back from the opened website must return to the Show section, not to the browser's home page
            try {
                val l = web.copyBackForwardList()
                val pi = l.currentIndex - 1
                val pu = if (pi >= 0) (l.getItemAtIndex(pi)?.url ?: "") else ""
                if (pi < 0 || isStart(pu) || pu == "about:blank") { errorUrl = null; onClose(); return }
            } catch (_: Throwable) {}
        }
        if (bad == null) {
            if (web.canGoBack()) web.goBack()
            return
        }
        errorUrl = null
        try {
            val list = web.copyBackForwardList()
            var i = list.currentIndex - 1
            while (i >= 0 && list.getItemAtIndex(i).url == bad) i--
            if (i >= 0 && !(hideAddressBar && (isStart(list.getItemAtIndex(i).url ?: "") || list.getItemAtIndex(i).url == "about:blank"))) web.goBackOrForward(i - list.currentIndex) else onClose()
        } catch (_: Throwable) {
            if (web.canGoBack()) web.goBack()
        }
    }

    private var wipeHistory = false   // a brand-new tab must not go "back" into the previous tab's pages
    private var guardUrl: String? = null  // page of the tab being reopened: a late home-page load must not replace it
    private var kb = 0                // keyboard height (0 = closed)
    private var baseW = 0
    private var baseH = 0
    private class Entry(val url: String, val title: String)
    private val prefs = ctx.getSharedPreferences("onair_browser", Context.MODE_PRIVATE)
    private var voiceLauncher: ActivityResultLauncher<Intent>? = null
    private var adsOn = prefs.getBoolean("ads", true)   // Block ads ON by default (old app); an explicit OFF in the menu is remembered
    private var adsExplicitOff = prefs.contains("ads") && !adsOn   // user chose OFF: the JS overlay guard stays off even in Play Now
    @Volatile private var intentUrl = ""      // destination of the last trusted tap (visible link / form), reported by AD_GUARD_JS
    @Volatile private var intentKind = ""     // link | form | button
    @Volatile private var intentLabel = ""
    @Volatile private var intentAt = 0L
    @Volatile private var chainUntil = 0L     // server-redirect chain off a deliberate tap (shortener / download wrapper) may finish
    private val intentToken = kotlin.random.Random.nextLong().toString(16) + kotlin.random.Random.nextLong().toString(16)   // page script cannot forge a trusted-tap intent without it
    private var darkOn = prefs.getBoolean("dark", false)
    private var translateOn = prefs.getBoolean("translateEn", false)
    private val trPool = Executors.newFixedThreadPool(6)
    private val trCache = java.util.concurrent.ConcurrentHashMap<String, String>()
    @Volatile private var trRescueAt = 0L
    @Volatile private var trRescueUrl = ""
    private val findBar = LinearLayout(ctx)
    private val findBox = EditText(ctx)
    private val findCount = TextView(ctx)
    private val findPrev = TextView(ctx)
    private val findNext = TextView(ctx)
    private val findClose = TextView(ctx)
    private val ui = Handler(Looper.getMainLooper())

    // ---- Undercover mode (a private tab: no history, nothing in "Recently watched")
    private var smart = prefs.getBoolean("uc_smart", false)     // Undercover address bar: false = Google, true = Onair smart search
    private var baseAccent = 0
    private var engDlg: FrameLayout? = null
    private var ucDlg: FrameLayout? = null
    private val ucHosts = HashSet<String>()   // sites opened in Undercover; their cookies and storage are removed when it closes
    private val undercover: Boolean get() = tabs.getOrNull(cur)?.incog == true
    fun isUndercover(): Boolean = undercover

    /** Every quality found for the video that starts with [url] (JSON list), or "" when there is only one. */
    fun qualityAlts(url: String): String = TubeDirect.altsJson(url.substringBefore('#')).ifEmpty { DirectVideo.altsJson(url.substringBefore('#')) }

    /** Short report for a hidden "Play Now" page that found nothing: website, videos seen, buttons pressed. */
    fun diag(): String {
        val sb = StringBuilder(hostOf(pageUrl) + " | videos " + hits.size + " | clicks " + stepCount + " | " + (web.title ?: "").take(30))
        // what was caught: kind, host, real size, and why it was not played (ad host / file / no quality)
        for (h in hits.take(4)) {
            val why = if (isAdHost(hostOf(h.url))) "ad" else if (h.ext.isNotEmpty() || h.kind == "file") "file" else if (h.dims.isEmpty() && h.kind != "m3u8m") "noQ" else "ok"
            sb.append("\n").append(h.kind).append(' ').append(hostOf(h.url).take(22)).append(' ')
                .append(h.dims.maxOfOrNull { shortSide(it) }?.let { it.toString() + "p" } ?: "-").append(' ').append(why)
        }
        if (humanShown) sb.append("\ncheck")
        return sb.toString()
    }
    private val io = Executors.newSingleThreadExecutor()
    private val labels = HashMap<String, String>()
    private val defLabels = mapOf(
        "ph" to "Search or enter address",
        "ssph" to "Smart search",
        "ssmulti" to "Found in more than one engine",
        "ssone" to "Found in one engine only",
        "sall" to "All",
        "simg" to "Images",
        "svid" to "Videos",
        "ssnone" to "No results could be read. Check your internet and try again.",
        "ssmore" to "See more",
        "ssload" to "Loading...",
        "ssend" to "No more results",
        "sspage" to "Page",
        "ssvisit" to "Visit page",
        "ssrel" to "Related images",
        "ssclose" to "Close",
        "wfrom" to "I wanna see from",
        "wsub" to "Add your favourite websites. Smart search will look in them first.",
        "won" to "Use my websites",
        "wfirst" to "Show them first",
        "wonly" to "Only these sites",
        "wph" to "example.com",
        "wsave" to "Save",
        "werr" to "Enter a valid website, like example.com",
        "wdup" to "Already added",
        "wmax" to "You can add up to 100 websites",
        "wempty" to "No websites yet. Type one above and tap +.",
        "wmine" to "From your websites",
        "wsOn" to "On",
        "wsOff" to "Off",
        "ssunav" to "Not available",
        "found" to "{n} videos found",
        "found1" to "1 video found",
        "title" to "Videos found",
        "copy" to "Copy",
        "copied" to "Link copied",
        "none" to "No video found yet. Start playing the video on the page, then tap here.",
        "desktop" to "Desktop site",
        "translate" to "Translate to English",
        "translating" to "Translating page to English...",
        "copypage" to "Copy page link",
        "cleardata" to "Clear history and cookies",
        "cleared" to "Browsing data cleared",
        "clearlist" to "Clear",
        "menu" to "Menu",
        "start" to "Browse the web",
        "tip" to "Open any page with a video. Onair finds it and plays it in the Onair player.",
        "errt" to "This page could not be opened",
        "errb" to "Check your internet connection and try again.",
        "retry" to "Try again",
        "nodl" to "This kind of download is not supported",
        "dl" to "Download",
        "dl_title" to "Download file!",
        "dl_link" to "Link",
        "dl_resume" to "Resume",
        "dl_yes" to "Yes",
        "dl_no" to "No",
        "dl_saveas" to "Save as",
        "dl_size" to "Size",
        "dl_unknown" to "Unknown",
        "dl_checking" to "Checking...",
        "dl_storage" to "Storage",
        "dl_free" to "free",
        "dl_total" to "Total",
        "dl_used" to "Used",
        "dl_folder" to "Save to",
        "dl_usetitle" to "Use webpage title as file name",
        "dl_wifi" to "Wi-Fi only",
        "dl_retry" to "Retry",
        "dl_parts" to "Number of parts",
        "dl_limit" to "Download speed limit",
        "dl_quality" to "Quality",
        "dl_add" to "Add",
        "dl_cancel" to "Cancel",
        "dl_start" to "Start",
        "dl_share" to "Share",
        "dl_added" to "Added to downloads",
        "dl_started" to "Download started",
        "dl_nospace" to "Not enough storage space",
        "dl_failed" to "Could not start the download",
        "dls" to "Downloads",
        "uc" to "Undercover",
        "uc_new" to "New Undercover tab",
        "uc_warn" to "Undercover does not save your history, but your internet provider and the websites you visit can still see your activity. When you close all Undercover tabs, their cookies and cache are removed. Files you download stay on your phone.",
        "uc_warn2" to "This phone's WebView is too old to keep Undercover logins separate from normal tabs, so a site you open in both may share its login. Update Android System WebView in Google Play.",
        "uc_ok" to "Got it",
        "uc_hide" to "Don't show again",
        "uc_tabs" to "Undercover tabs",
        "tabs_normal" to "Normal tabs",
        "uc_normal" to "Search (Google)",
        "uc_smart" to "Smart search",
        "dl_none" to "No downloads yet.",
        "dl_pauseall" to "Pause all",
        "dl_resumeall" to "Resume all",
        "dl_clearfin" to "Clear finished",
        "dl_pause" to "Pause",
        "dl_resume" to "Resume",
        "dl_retry" to "Retry",
        "dl_play" to "Play",
        "dl_open" to "Open",
        "dl_delete" to "Delete",
        "dl_remove" to "Remove",
        "dl_sure" to "Tap again",
        "dl_missing" to "File not found",
        "dl_noapp" to "No app can open this file",
        "dl_s_queued" to "Queued",
        "dl_s_run" to "Downloading",
        "dl_s_save" to "Saving",
        "dl_s_wifi" to "Waiting for Wi-Fi",
        "dl_s_pause" to "Paused",
        "dl_s_done" to "Done",
        "dl_s_fail" to "Failed",
        "bms" to "Bookmarks",
        "hist" to "History",
        "settings" to "Settings",
        "vd" to "Video Detection",
        "ready" to "Ready to detect media",
        "voice" to "Voice search",
        "voicena" to "Voice search is not available on this device",
        "addsite" to "Add website",
        "addph" to "Website address (e.g. example.com)",
        "addname" to "Website name (optional)",
        "addok" to "Add",
        "addno" to "Cancel",
        "addbad" to "Enter a valid website address",
        "nobm" to "No bookmarks yet. Open the menu on any page and choose Bookmark this page.",
        "nohist" to "No history yet.",
        "bmthis" to "Bookmark this page",
        "find" to "Find in page",
        "findph" to "Find in page",
        "share" to "Share link",
        "dark" to "Dark mode for websites",
        "ads" to "Block ads",
        "adb" to "AdBlock",
        "newtab" to "New tab",
        "tabs" to "Tabs",
        "closeall" to "Close all tabs",
        "speed" to "Speed test",
        "st_tap" to "Tap to start",
        "st_ping" to "Ping",
        "st_down" to "Download",
        "st_up" to "Upload",
        "st_again" to "Test again",
        "st_jitter" to "Jitter",
        "st_data" to "Data used",
        "st_note" to "Real measurement against Cloudflare. Uses some mobile data.",
        "st_s1" to "Measuring latency...",
        "st_s2" to "Measuring download...",
        "st_s3" to "Measuring upload...",
        "st_noup" to "Upload could not be measured"
    )
    private var accent = 0xFFF3F1EA.toInt()
    private var light = false
    private var started = false
    private var pageUrl = ""
    private var loading = false
    private var paused = false
    private var desktop = false
    private var curUa = ua
    private var sheetMode = SM_VIDEOS
    private var customView: View? = null
    private var customCb: WebChromeClient.CustomViewCallback? = null
    private var chrome: WebChromeClient? = null

    /** Keeps the page "on screen" for Chromium while a video/audio plays in the background, so the screen turning off does not stop it. */
    private fun newWebView(): WebView = object : WebView(ctx) {
        override fun onWindowVisibilityChanged(visibility: Int) {
            super.onWindowVisibilityChanged(if (keepBg && mediaPlaying) View.VISIBLE else visibility)
        }
    }

    // The page that is on screen. Normal tabs use [normalWeb]; Undercover tabs use [ucWeb], a second page
    // with its own profile (its own cookies, logins, storage and cache) that is thrown away when Undercover closes.
    private var web: WebView = newWebView()
    private val normalWeb: WebView = web
    private var ucWeb: WebView? = null
    private val bar = LinearLayout(ctx)
    private val closeBtn = Ico(ctx, I_CLOSE, "Close")
    private val urlPill = LinearLayout(ctx)
    // Movie catalogue pages can open in a clean in-app view without exposing the site address.
    private var hideAddressBar = false
    private val lockIco = Ico(ctx, I_SEARCH)
    private val engBtn = Ico(ctx, I_UNDER, "Undercover")
    private val urlBox = EditText(ctx)
    private val clearBtn = Ico(ctx, I_CLOSE, "Clear")
    private val reloadBtn = Ico(ctx, I_RELOAD, "Reload")
    private val loadBar = LoadBar(ctx)
    // the page area: also watches for a pull-down at the top of a page (pull to refresh)
    private val page = object : FrameLayout(ctx) {
        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            if (ev.actionMasked == MotionEvent.ACTION_DOWN) {
                if (idleHidden) {
                    // #25: in Show mode the "..." capsule sits over the site's own
                    // top-right Login; a touch there must reach the page, not bring
                    // the capsule back over it. Only a top-left touch revives it.
                    if (!hideAddressBar || ev.x < width * 0.25f) {
                        ui.removeCallbacks(touchBack)
                        ui.post(touchBack)      // shows at once; if the keyboard opens meanwhile (typing in a site's search box) the bar hides again
                    }
                } else armIdle()
            }
            return pullIntercept(ev)
        }
        override fun onTouchEvent(ev: MotionEvent): Boolean = pullTouch(ev)
        override fun requestDisallowInterceptTouchEvent(disallow: Boolean) {}
    }
    private val veil = FrameLayout(ctx)
    private val spin = Spinner(ctx)
    private val pill = TextView(ctx)
    private val navWrap = FrameLayout(ctx)
    private val actions = LinearLayout(ctx)   // top-right glass capsule: new tab, videos found, menu
    private val nav = LinearLayout(ctx)
    private val navBack = Ico(ctx, I_BACK, "Back")
    private val navFwd = Ico(ctx, I_FWD, "Forward")
    private val navHome = Ico(ctx, I_HOME, "Home")
    private val navNew = Ico(ctx, I_NEWTAB, "New tab")
    private val newCell = FrameLayout(ctx)     // holds the "+" button and the number of open tabs
    private val tabBadge = TextView(ctx)
    private var wheel: TabWheel? = null
    private var wheelRoot: FrameLayout? = null
    private val navVideos = Ico(ctx, I_PLAY, "Videos")
    private val navMore = Ico(ctx, I_MORE, "Menu")
    private val gapView = View(ctx)
    private val badge = TextView(ctx)
    private val sheet = FrameLayout(ctx)
    private val panel = LinearLayout(ctx)
    private val handle = View(ctx)
    private val sheetTitle = TextView(ctx)
    private val sheetAct = TextView(ctx)
    private val list = LinearLayout(ctx)
    private val scroll = MaxScroll(ctx) { (this@BrowserOverlay.height * 0.6f).toInt().coerceAtLeast(dp(120)) }

    // ---- spring motion: bars that hide while scrolling, expanding address pill, bottom sheet, videos pill, pull to refresh
    private var collapsed = false
    // Top buttons hide by themselves after 2 s without touching the page, so the website's own search/menu is free to use
    private val idleSpr = Spr(300f, 32f, 0.002f) { applyTop() }      // 0 = top bar shown, 1 = hidden (no touch for 2 s)
    private var idleHidden = false
    private val idleRun = Runnable { hideTopIdle() }
    private val touchBack = Runnable { if (idleHidden && kb == 0) showTopIdle() }   // a touch brings the bar back, unless the person is typing
    private var dirAcc = 0f
    private val barSpr = Spr(300f, 30f, 0.002f) { applyBars(); applyTop() }      // 0 = bars shown, 1 = hidden by scrolling
    private val focusSpr = Spr(420f, 26f, 0.002f) { applyFocus(); applyTop() }   // 0 = normal address pill, 1 = expanded (typing)
    private val pillSpr = Spr(330f, 22f, 0.002f) { applyBars() }                 // 0 = "videos found" pill hidden, 1 = shown
    private val sheetSpr = Spr(420f, 36f, 0.4f) { applySheetY(it) }.also { sp ->
        sp.onRest = { if (sp.target > 0f) sheet.visibility = View.GONE }
    }
    private val pullSpr = Spr(320f, 28f, 0.4f) { applyPull(it) }.also { sp ->
        sp.onRest = { if (sp.target <= 0f && !refreshing) ptr.visibility = View.GONE }
    }
    private val ptr = FrameLayout(ctx)              // round glass button that shows while pulling
    private val ptrIco = Ico(ctx, I_RELOAD)
    private var ptrSpin: ValueAnimator? = null
    private val pSlop = ViewConfiguration.get(ctx).scaledTouchSlop.toFloat()
    private var pullArmed = false     // the finger went down at the top of the page
    @Volatile private var pullBlock = false   // a sheet inside the page is open: dragging down must scroll it, not refresh the page
    private var pullActive = false    // the finger is pulling the page down
    private var pullHaptic = false
    private var refreshing = false
    private var refreshT0 = 0L
    private var pDownX = 0f
    private var pDownY = 0f
    private var pVt: VelocityTracker? = null
    private val refreshEnd = Runnable { endRefresh() }

    private val showVeil = Runnable { revealVeil() }
    private val dropVeil = Runnable { hideVeil() }

    /** Subtitle files that the website's own player used (see SNIFF_JS). Sent to the Onair player when the video starts. */
    private class SubHit(val url: String, val label: String, val lang: String, val ref: String)
    private val subs = ArrayList<SubHit>()

    private fun addSub(url0: String, label: String, lang: String, ref: String) {
        val url = url0.substringBefore('#')
        val file = url.substringBefore('?').substringAfterLast('/')
        if (!url.startsWith("http", true) || subs.size >= 48 || subs.any { it.url == url }) return
        if (Regex("thumb|storyboard|sprite|preview|seek", RegexOption.IGNORE_CASE).containsMatchIn(file)) return
        // mysubsplay-style names carry only a code: eng-2.vtt, spa-4.vtt
        val code = lang.trim().ifBlank {
            Regex("(?:^|[-_.])(eng|ben|hin|jpn|spa|fre|fra|ger|deu|ita|por|rus|ara|tur|kor|chi|zho|dut|nld|swe|dan|fin|nob|nor|ind|vie|tha|pol|ukr)(?:[-_.]\\d+)?\\.(?:vtt|srt|ass|ssa|ttml|dfxp)$", RegexOption.IGNORE_CASE)
                .find(file)?.groupValues?.get(1)?.lowercase() ?: ""
        }
        subs.add(SubHit(url, label.trim(), code, ref))
    }

    fun subsJson(): String {
        val a = JSONArray()
        // English first, so it is never pushed past a cap by other languages
        val sorted = subs.sortedBy { x ->
            when {
                x.lang.equals("eng", true) || x.lang.equals("en", true) || x.label.contains("english", true) -> 0
                x.lang.equals("ben", true) || x.lang.equals("bn", true) -> 1
                else -> 2
            }
        }
        for (x in sorted) a.put(JSONObject().put("u", x.url).put("l", x.label).put("c", x.lang).put("r", x.ref))
        return a.toString()
    }

    /** Called by the web page's own script (see SNIFF_JS). */
    inner class Sniff {
        @JavascriptInterface
        fun sub(url: String, label: String, lang: String, ref: String) {
            ui.post { addSub(url, label, lang, ref) }
        }

        @JavascriptInterface
        fun found(url: String, kind: String, ref: String, title: String) {
            note(url, kind, ref, title)
        }

        /** Real video sizes, like "1920x1080,1280x720". */
        @JavascriptInterface
        fun bg(): Boolean = keepBg

        @JavascriptInterface
        fun info(art: String, sub: String) {
            ui.post { mediaArt = art.take(800); mediaSub = sub.take(80) }
        }

        @JavascriptInterface
        fun media(frame: String, playing: Boolean) {
            ui.post {
                if (playing) playingFrames.add(frame) else playingFrames.remove(frame)
                val now = playingFrames.isNotEmpty()
                if (now != mediaPlaying) {
                    mediaPlaying = now
                    val t = try { web.title } catch (_: Throwable) { null }
                    onMedia(now, if (t.isNullOrBlank()) "Browser" else t.removeSuffix(" - YouTube"))
                }
            }
        }

        @JavascriptInterface
        fun pullLock(on: Boolean) { pullBlock = on }

        /** The search page asks to show a search engine's own page on screen, to solve its check (captcha). */
        @JavascriptInterface
        fun verify(name: String, q: String) { ui.post { showVerify(name, q) } }

        /** Page text -> English, native HTTP so site CSP cannot block it. */
        @JavascriptInterface
        fun translate(json: String, id: Int) {
            trPool.execute {
                val out = JSONArray()
                try {
                    val src = JSONArray(json)
                    val list = (0 until src.length()).map { src.optString(it) }
                    val done = translateBatch(list)
                    for (v in done) out.put(v)
                } catch (_: Throwable) {
                }
                ui.post {
                    try {
                        web.evaluateJavascript(
                            "window.__onairTrDone&&window.__onairTrDone(" + id + "," +
                                JSONObject.quote(out.toString()) + ")", null)
                    } catch (_: Throwable) {
                    }
                }
            }
        }

        @JavascriptInterface
        fun res(url: String, sizes: String) {
            ui.post { addRes(url, sizes.take(3000)) }
        }
    }

    init {
        isClickable = true // the app underneath must not receive touches

        val col = FrameLayout(ctx)
        val topWrap = LinearLayout(ctx)
        topWrap.orientation = LinearLayout.VERTICAL
        topWrap.clipChildren = false   // scaled / moved capsules must not be cut at the edges
        topWrap.clipToPadding = false
        col.clipChildren = false
        col.clipToPadding = false

        // ---- top bar: close, address pill (with reload inside)
        bar.orientation = LinearLayout.HORIZONTAL
        bar.gravity = Gravity.CENTER_VERTICAL
        bar.setPadding(dp(14), dp(6), dp(14), dp(4))
        bar.clipToPadding = false      // the capsules slide into the side padding; do not cut them there
        bar.clipChildren = false
        bar.addView(closeBtn, LinearLayout.LayoutParams(dp(34), dp(34)))

        urlPill.orientation = LinearLayout.HORIZONTAL
        urlPill.gravity = Gravity.CENTER_VERTICAL
        urlPill.setPadding(dp(4), 0, dp(4), 0)
        urlPill.addView(lockIco, LinearLayout.LayoutParams(dp(30), dp(34)))
        engBtn.visibility = View.GONE
        engBtn.setOnClickListener { showEngineMenu() }
        urlPill.addView(engBtn, LinearLayout.LayoutParams(dp(30), dp(34)))
        urlBox.setBackgroundColor(Color.TRANSPARENT)
        urlBox.setPadding(0, 0, 0, 0)
        urlBox.gravity = Gravity.CENTER_VERTICAL
        urlBox.isSingleLine = true
        urlBox.textSize = 13f
        urlBox.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        urlBox.imeOptions = EditorInfo.IME_ACTION_GO
        urlBox.setSelectAllOnFocus(true)
        urlBox.ellipsize = TextUtils.TruncateAt.END
        urlBox.setOnEditorActionListener { _, actionId, ev ->
            if (actionId == EditorInfo.IME_ACTION_GO ||
                (ev != null && ev.keyCode == KeyEvent.KEYCODE_ENTER && ev.action == KeyEvent.ACTION_DOWN)) {
                go()
                true
            } else false
        }
        urlBox.setOnFocusChangeListener { _, focus -> onUrlFocus(focus) }
        urlBox.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
            override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) { refreshClear() }
            override fun afterTextChanged(s: Editable?) {}
        })
        urlPill.addView(urlBox, LinearLayout.LayoutParams(0, -1, 1f))
        clearBtn.visibility = View.GONE
        urlPill.addView(clearBtn, LinearLayout.LayoutParams(dp(32), dp(34)))
        val pillBarLp = LinearLayout.LayoutParams(0, dp(34), 1f)
        pillBarLp.leftMargin = dp(8)
        bar.addView(urlPill, pillBarLp)
        topWrap.addView(bar, LinearLayout.LayoutParams(-1, -2))

        topWrap.addView(loadBar, LinearLayout.LayoutParams(-1, dp(5)))

        // ---- page + loading veil + floating "videos found" pill
        page.addView(web, FrameLayout.LayoutParams(-1, -1))
        ptr.visibility = View.GONE
        ptr.addView(ptrIco, FrameLayout.LayoutParams(dp(22), dp(22), Gravity.CENTER))
        ptrIco.touchFx = false
        ptrIco.isClickable = false
        page.addView(ptr, FrameLayout.LayoutParams(dp(44), dp(44), Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        veil.visibility = View.GONE
        veil.isClickable = true
        veil.addView(spin, FrameLayout.LayoutParams(dp(76), dp(76), Gravity.CENTER))
        page.addView(veil, FrameLayout.LayoutParams(-1, -1))
        pill.textSize = 14f
        pill.typeface = Typeface.DEFAULT_BOLD
        pill.gravity = Gravity.CENTER
        pill.setPadding(dp(14 + 18), dp(14 + 11), dp(14 + 18), dp(14 + 11))
        pill.visibility = View.GONE
        pressable(pill) { showSheet(SM_VIDEOS) }
        val pillLp = FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
        pillLp.bottomMargin = dp(28)
        page.addView(pill, pillLp)
        // find-in-page bar (hidden until "Find in page" is chosen in the menu)
        findBar.orientation = LinearLayout.HORIZONTAL
        findBar.gravity = Gravity.CENTER_VERTICAL
        findBar.setPadding(dp(16), 0, dp(6), 0)
        findBar.visibility = View.GONE
        findBox.setBackgroundColor(Color.TRANSPARENT)
        findBox.setPadding(0, 0, 0, 0)
        findBox.isSingleLine = true
        findBox.textSize = 15f
        findBox.inputType = InputType.TYPE_CLASS_TEXT
        findBox.imeOptions = EditorInfo.IME_ACTION_SEARCH
        findBox.setOnEditorActionListener { _, _, _ ->
            web.findNext(true)
            true
        }
        findBox.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
            override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) {
                val q = s?.toString() ?: ""
                if (q.isEmpty()) {
                    web.clearMatches()
                    findCount.text = ""
                } else web.findAllAsync(q)
            }
            override fun afterTextChanged(s: Editable?) {}
        })
        web.setFindListener { active, total, _ ->
            findCount.text = if (findBox.text.isEmpty()) "" else if (total == 0) "0" else (active + 1).toString() + "/" + total
        }
        findBar.addView(findBox, LinearLayout.LayoutParams(0, -1, 1f))
        findCount.textSize = 13f
        findCount.setPadding(dp(6), 0, dp(8), 0)
        findBar.addView(findCount, LinearLayout.LayoutParams(-2, -2))
        for ((tv, sym) in listOf(findPrev to "\u25B2", findNext to "\u25BC", findClose to "\u2715")) {
            tv.text = sym
            tv.textSize = 16f
            tv.gravity = Gravity.CENTER
            findBar.addView(tv, LinearLayout.LayoutParams(dp(44), dp(44)))
        }
        pressable(findPrev) { web.findNext(false) }
        pressable(findNext) { web.findNext(true) }
        pressable(findClose) { hideFind() }
        val findLp = FrameLayout.LayoutParams(-1, dp(52), Gravity.BOTTOM)
        findLp.setMargins(dp(12), 0, dp(12), dp(28))
        page.addView(findBar, findLp)
        col.addView(page, FrameLayout.LayoutParams(-1, -1))
        col.addView(topWrap, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))

        // ---- top-right buttons (a small glass capsule): new tab, videos found, menu
        actions.orientation = LinearLayout.HORIZONTAL
        actions.gravity = Gravity.CENTER
        actions.setPadding(dp(3), 0, dp(3), 0)
        newCell.addView(navNew, FrameLayout.LayoutParams(-1, -1))
        tabBadge.textSize = 9f
        tabBadge.typeface = Typeface.DEFAULT_BOLD
        tabBadge.gravity = Gravity.CENTER
        tabBadge.minWidth = dp(14)
        tabBadge.setPadding(dp(3), 0, dp(3), 0)
        tabBadge.visibility = View.GONE
        tabBadge.translationX = dp(9).toFloat()
        tabBadge.translationY = -dp(9).toFloat()
        newCell.addView(tabBadge, FrameLayout.LayoutParams(-2, dp(14), Gravity.CENTER))
        actions.addView(newCell, LinearLayout.LayoutParams(dp(30), dp(34)))
        val videosCell = FrameLayout(ctx)
        videosCell.addView(navVideos, FrameLayout.LayoutParams(-1, -1))
        badge.textSize = 9f
        badge.typeface = Typeface.DEFAULT_BOLD
        badge.gravity = Gravity.CENTER
        badge.minWidth = dp(14)
        badge.setPadding(dp(3), 0, dp(3), 0)
        badge.visibility = View.GONE
        badge.translationX = dp(9).toFloat()
        badge.translationY = -dp(9).toFloat()
        videosCell.addView(badge, FrameLayout.LayoutParams(-2, dp(14), Gravity.CENTER))
        actions.addView(videosCell, LinearLayout.LayoutParams(dp(30), dp(34)))
        actions.addView(navMore, LinearLayout.LayoutParams(dp(30), dp(34)))
        actions.addView(gapView, 1, LinearLayout.LayoutParams(0, 1, 1f))   // Show section: pushes "+" to the left corner and "..." to the right
        val actLp = LinearLayout.LayoutParams(dp(96), dp(34))
        actLp.leftMargin = dp(8)
        bar.addView(actions, actLp)

        // ---- bottom sheet (found videos, or the menu)
        sheet.visibility = View.GONE
        sheet.isClickable = true
        sheet.setOnClickListener { hideSheet() }
        panel.orientation = LinearLayout.VERTICAL
        panel.isClickable = true // taps on the panel must not close the sheet
        panel.setPadding(dp(16), dp(10), dp(16), dp(20))
        val handleLp = LinearLayout.LayoutParams(dp(40), dp(4))
        handleLp.gravity = Gravity.CENTER_HORIZONTAL
        handleLp.bottomMargin = dp(14)
        panel.addView(handle, handleLp)
        val head = LinearLayout(ctx)
        head.orientation = LinearLayout.HORIZONTAL
        head.gravity = Gravity.CENTER_VERTICAL
        sheetTitle.textSize = 18f
        sheetTitle.typeface = Typeface.DEFAULT_BOLD
        head.addView(sheetTitle, LinearLayout.LayoutParams(0, -2, 1f))
        sheetAct.textSize = 13f
        sheetAct.typeface = Typeface.DEFAULT_BOLD
        sheetAct.setPadding(dp(14), dp(7), dp(14), dp(7))
        pressable(sheetAct) { sheetAction() }
        head.addView(sheetAct, LinearLayout.LayoutParams(-2, -2))
        val headLp = LinearLayout.LayoutParams(-1, -2)
        headLp.bottomMargin = dp(12)
        panel.addView(head, headLp)
        list.orientation = LinearLayout.VERTICAL
        scroll.isVerticalScrollBarEnabled = false
        scroll.overScrollMode = View.OVER_SCROLL_NEVER
        scroll.addView(list, FrameLayout.LayoutParams(-1, -2))
        panel.addView(scroll, LinearLayout.LayoutParams(-1, -2))
        sheet.addView(panel, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))

        addView(col, FrameLayout.LayoutParams(-1, -1))
        addView(sheet, FrameLayout.LayoutParams(-1, -1))

        closeBtn.setOnClickListener { onClose() }
        reloadBtn.setOnClickListener { if (loading) web.stopLoading() else web.reload() }
        clearBtn.setOnClickListener { urlBox.setText("") }
        lockIco.setOnClickListener { focusUrl() }
        navBack.setOnClickListener { if (web.canGoBack()) goBackSmart() }
        navFwd.setOnClickListener { if (web.canGoForward()) web.goForward() }
        navHome.setOnClickListener { loadStart() }
        navNew.setOnClickListener { if (tabs.size > 1) openSwitcher() else newTab() }
        navNew.setOnLongClickListener {
            showSheet(SM_TABS)
            true
        }
        navVideos.setOnClickListener {
            if (hits.isEmpty()) Toast.makeText(ctx, t("none"), Toast.LENGTH_LONG).show() else showSheet(SM_VIDEOS)
        }
        navMore.setOnClickListener { showSheet(SM_MENU) }

        setupWeb()
        applyTheme()
        refreshNav()
        refreshUrlUi()
        refreshTabBadge()
    }

    // ------------------------------------------------------------ keyboard: bottom things stay where they are

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        super.onSizeChanged(w, h, ow, oh)
        // The app window gets shorter while the keyboard is open. Remember the full size to know how tall the keyboard is.
        if (w != baseW || h > baseH) {
            baseW = w
            baseH = h
        }
        val k = baseH - h
        setKb(if (k > dp(120)) k else 0)
    }

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        if (changedView === this) baseW = 0   // measure the full size again after hide/show
    }

    /** Pushes the bottom bar, the "videos found" popup and the soft glows back to their normal place (the keyboard covers them). */
    private fun setKb(k: Int) {
        if (k == kb) return
        kb = k
        // typing in a website's box: top buttons stay away; when typing is over they come back
        if (k > 0) {
            ui.removeCallbacks(touchBack)
            hideTopIdle()
        } else {
            showTopIdle()
        }
        applyBars()
        (background as? Ambient)?.shiftY = k.toFloat()
        invalidate()
    }

    // ------------------------------------------------------------ public

    /** cfg (JSON from the app page): accent colour, light/dark, translated labels. */
    fun configure(cfg: String) {
        try {
            val o = JSONObject(cfg)
            light = o.optBoolean("light", false)
            hideAddressBar = o.optBoolean("hideAddress", false)
            urlPill.visibility = if (hideAddressBar) View.GONE else View.VISIBLE
            bar.gravity = if (hideAddressBar) (Gravity.END or Gravity.CENTER_VERTICAL) else Gravity.CENTER_VERTICAL
            // Show section only: no close (X) button and no Play button (videos are found by themselves; Back closes the page)
            closeBtn.visibility = if (hideAddressBar) View.GONE else View.VISIBLE
            (navVideos.parent as? View)?.visibility = if (hideAddressBar) View.GONE else View.VISIBLE
            (actions.layoutParams as? LinearLayout.LayoutParams)?.let { lp ->
                lp.width = actionsWidth()
                lp.leftMargin = if (hideAddressBar) 0 else dp(8)
                lp.height = if (hideAddressBar) dp(40) else dp(34)
                actions.layoutParams = lp
            }
            // Show section only: two small separate round buttons, "+" at the top-left and "..." at the top-right
            gapView.visibility = if (hideAddressBar) View.VISIBLE else View.GONE
            actions.setPadding(if (hideAddressBar) 0 else dp(3), 0, if (hideAddressBar) 0 else dp(3), 0)
            val cellW = if (hideAddressBar) dp(34) else dp(30)   // #25: smaller, covers less of the site header
            val cellH = if (hideAddressBar) dp(34) else dp(34)
            for (v in listOf<View>(newCell, navMore)) {
                (v.layoutParams as? LinearLayout.LayoutParams)?.let { lp -> lp.width = cellW; lp.height = cellH; v.layoutParams = lp }
            }
            if (hideAddressBar) bar.setPadding(dp(14), dp(3), dp(14), dp(2)) else bar.setPadding(dp(14), dp(6), dp(14), dp(4))
            bar.post { applyTop() }
            accent = try { Color.parseColor(o.optString("ac")) } catch (_: Throwable) { textCol() }
            baseAccent = accent
            if (undercover) accent = textCol()
            val l = o.optJSONObject("l")
            if (l != null) for (k in l.keys()) labels[k] = l.optString(k)
        } catch (_: Throwable) {
        }
        applyTheme()
        refreshPill()
        armIdle()   // #25: top buttons auto-hide after opening even if the page never finishes loading
        // Open supported destinations directly inside Onair's browser overlay.
        var open = ""
        try { open = JSONObject(cfg).optString("open") } catch (_: Throwable) {}
        open = TubeDirect.mobileHq(open)   // HQporner: the plain host often says "page not found", the mobile host opens the video
        // Show section "Play Now": the best video found on the opened page starts by itself (once per opening)
        autoPlay = try { JSONObject(cfg).optBoolean("auto", false) } catch (_: Throwable) { false }
        autoTitle = try { JSONObject(cfg).optString("title", "").take(90) } catch (_: Throwable) { "" }
        noDirect = try { JSONObject(cfg).optBoolean("noDirect", false) } catch (_: Throwable) { false }
        expectCode = try { JSONObject(cfg).optString("expectCode", "") } catch (_: Throwable) { "" }
        if (autoPlay) PlayTrace.begin(open.take(90))
        javGgGigaResolve = autoPlay && isJavGgGigaHost(hostOf(open))
        autoPending = false
        domHtmlFor = ""
        doodJsFor = ""
        directStarted = false
        hqSwapDone = false
        stepCount = 0; tapAt = 0L; centreTaps = 0; popupRetaps = 0; noPlayerGrace = false; autoPageStarted = open.isEmpty(); if (humanShown) { humanShown = false; onHuman(false) }
        serverTry = 0; serversNone = false; serverChecked = false; backupHit = null; frameTried = false
        hits.clear(); subs.clear(); autoSince = 0L; dvGen++; dvFound.clear(); dvWait = false   // new session: a previous page's hit must never reach the new channel
        qFailed.clear(); qCur = 0; qPageUrl = ""; dlStepUrl = ""; dlRetry = 0; dlFlow = false; dlWaitSince = 0L; stepBonus = 0
        ui.removeCallbacks(dlRun)
        ui.removeCallbacks(serverRun)
        // no good video after 10 s: try the next server (aniwatch shows its video late, after the ads: 22 s)
        if (autoPlay) ui.postDelayed(serverRun, if (open.contains("aniwatch", true)) 22000L else if (open.contains("jav.guru", true)) 4000L else if (open.contains("supjav", true)) 2500L else 20000L)
        if (autoPlay) startNudges(open.contains("hanime.tv", true) || aggEmbedHost(hostOf(open)))
        // Aagmaal / IsitMaal: the video sits in a player frame between adverts: it is opened directly if the page itself shows no real video in 6 s
        if (autoPlay && (open.contains("aagmaal.com", true) || open.contains("isitmaal.com", true) || open.contains("cinejoy.zip", true) || open.contains("nightflix.st", true) || open.contains("koddo.to", true) || open.contains("kissasian", true) || open.contains("dramacool", true) || open.contains("javgiga", true) || open.contains("javmost", true) || open.contains("njav", true) || open.contains("javtiful", true))) { val g0 = nudgeGen; ui.postDelayed({ if (g0 == nudgeGen && autoPlay && bestAutoHit() == null) openPlayerFrame(early = true) }, 6000L) } /* JAV embed frame (sexjavhd/findjav) opened at 6s, not after 20s server watch */
        // JAV websites: the real video address is read over the network first (fast, no ads, no buttons).
        // The hidden-browser way above keeps running as the backup when nothing is found.
        if (autoPlay && !noDirect && DirectVideo.supports(open)) {
            val dvUa = curUa
            val dvPage = open
            val dvG = dvGen
            try {
                tvRuns++
                tvSince = System.currentTimeMillis()
                tvHold = TubeDirect.supports(dvPage) || DirectVideo.holdsAds(dvPage)
                Thread {
                    try {
                        DirectVideo.run(
                            dvPage, dvUa,
                            { autoPlay && dvG == dvGen },
                            { t -> ui.post { if (autoPlay && dvG == dvGen) PlayTrace.add(t) } },
                            { f -> directFound(f.url, f.kind, f.ref, dvG) },
                            onGone = { ui.post { if (autoPlay && dvG == dvGen && !directStarted) giveUpSite() } }
                        )
                    } catch (_: Throwable) {
                    } finally {
                        ui.post { if (tvRuns > 0) tvRuns-- }
                    }
                }.start()
            } catch (_: Throwable) {
            }
        }
        autoSeason = try { JSONObject(cfg).optInt("season", 0) } catch (_: Throwable) { 0 }
        autoEp = try { JSONObject(cfg).optInt("episode", 0) } catch (_: Throwable) { 0 }
        autoQ = try { JSONObject(cfg).optInt("quality", 0) } catch (_: Throwable) { 0 }
        autoAud = try { val _a = JSONObject(cfg).optString("audio", ""); if (_a == "dub" || _a == "sub" || _a in listOf("Hindi","Tamil","Telugu","Malayalam","English","Japanese","Kannada","Bengali","Korean","Marathi")) _a else "" } catch (_: Throwable) { "" }
        autoAudNo = try { JSONObject(cfg).optString("audioNo", "") } catch (_: Throwable) { "" }
        // adverts the app already met on this page (short videos): never chosen again; the title words of the page help to find the real video
        skipUrls = try { val a = JSONObject(cfg).optJSONArray("skip"); val st = HashSet<String>(); if (a != null) for (i in 0 until a.length()) st.add(a.optString(i).substringBefore('#')); st } catch (_: Throwable) { emptySet() }
        pageTokens = slugTokens(open)
        dubDone = false; dubHave = false; dubBusy = false; dubTries = 0; dubReadyAt = 0L; dubT0 = System.currentTimeMillis()
        if (autoPlay && autoAud.isNotEmpty()) ui.postDelayed(serverRun, 5000L)   // the Dub step starts as soon as the episode page is there
        val yt = open.startsWith("https://m.youtube.com/") || open.startsWith("https://www.youtube.com/")
        val movieHost = try { Uri.parse(open).host?.lowercase().orEmpty() } catch (_: Throwable) { "" }
        val movieHub = listOf("movielinkbd.cx", "movielinkbd.de", "movielinkbd.com", "movielinkbd.one", "movielinkbd.tv", "movielinkbd.work", "movielinkbd.shop")
            .any { movieHost == it || movieHost.endsWith(".$it") }
        try { web.settings.mediaPlaybackRequiresUserGesture = !(yt || autoPlay) } catch (_: Throwable) {}
        // "Play Now" only: pages may open a window by script (the helper's button press carries no finger); onCreateWindow still drops ads
        try { web.settings.javaScriptCanOpenWindowsAutomatically = autoPlay } catch (_: Throwable) {}
        // "Play Now" page is hidden: pictures are not needed, so it loads faster
        try { web.settings.blockNetworkImage = autoPlay } catch (_: Throwable) {}
        // Show section: a result page the person picked is opened directly (any website, no address bar).
        val direct = hideAddressBar && (open.startsWith("https://") || open.startsWith("http://"))
        val goOpen = yt || movieHub || direct
        // The browser home page loads only when no website is being opened, so it never flashes first.
        if (!started) {
            started = true
            if (!goOpen) loadStart()
        }
        val openRef = try { JSONObject(cfg).optString("referer", "") } catch (_: Throwable) { "" }   // the page that holds this player (some players open only with it)
        if (goOpen) ui.post { if (openRef.isNotBlank()) { try { web.loadUrl(open, mapOf("Referer" to openRef)) } catch (_: Throwable) { web.loadUrl(open) } } else web.loadUrl(open) }
    }

    // Flutter host entry points
    fun openUndercover() = newTab(true)
    fun openUrl(u: String) { web.post { web.loadUrl(u) } }

    fun handleBack() {
        if (dlDlg != null) {
            closeDownload()
            return
        }
        if (verifyDlg != null) {
            closeVerify()
            return
        }
        if (addDlg != null) {
            closeAddSite()
            return
        }
        if (speedView != null) {
            closeSpeed()
            return
        }
        if (customView != null) {
            chrome?.onHideCustomView()
            return
        }
        if (wheelRoot != null) {
            closeSwitcher()
            return
        }
        if (urlBox.hasFocus()) {
            endEdit()
            return
        }
        if (findBar.visibility == View.VISIBLE) hideFind()
        else if (sheet.visibility == View.VISIBLE) hideSheet()
        else if (web.canGoBack()) goBackSmart()
        else onClose()
    }

    fun onHostPause() {
        speedView?.halt()
        try {
            web.evaluateJavascript(
                "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})", null
            )
            paused = true
            // the page is paused a moment later, so the "pause" above can still run
            ui.postDelayed({
                if (paused) {
                    try { web.onPause() } catch (_: Throwable) {}
                }
            }, 250)
        } catch (_: Throwable) {
        }
    }

    /** Background play on websites; read by the page script when a page starts loading. */
    @Volatile var keepBg: Boolean = true

    private val playingFrames = HashSet<String>()
    /** Cover and source of the playing page, for the notification. */
    var mediaArt: String = ""; private set
    var mediaSub: String = ""; private set
    @Volatile private var mediaPlaying = false

    fun isMediaPlaying(): Boolean = mediaPlaying

    /**
     * The app went to the background (home button / screen off).
     * [keep] = true and a video/audio is playing: leave the page running so the sound continues.
     */
    fun onHostStop(keep: Boolean) {
        speedView?.halt()
        setBgQuality(true)
        if (keep && mediaPlaying) { keepAlive(); return }
        if (!keep) { onHostPause(); return }
        // the "playing" report may not have arrived yet: ask the page directly
        try {
            web.evaluateJavascript(
                "(function(){var l=document.querySelectorAll('video,audio');" +
                    "for(var i=0;i<l.length;i++){if(!l[i].paused&&!l[i].ended)return 1}return 0})()"
            ) { r ->
                if (r == "1") {
                    keepAlive()
                    if (!mediaPlaying) {
                        mediaPlaying = true
                        val t = try { web.title } catch (_: Throwable) { null }
                        onMedia(true, if (t.isNullOrBlank()) "Browser" else t.removeSuffix(" - YouTube"))
                    }
                } else onHostPause()
            }
        } catch (_: Throwable) { onHostPause() }
    }

    /** The page must go on running (timers, player) while the app is in the background. */
    private fun keepAlive() {
        paused = false
        try { web.onResume(); web.resumeTimers() } catch (_: Throwable) {}
    }

    fun pauseMedia() {
        try {
            web.evaluateJavascript(
                "(function(){try{var p=document.getElementById('movie_player');if(p&&p.pauseVideo)p.pauseVideo()}catch(e){}" +
                    "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})})()", null
            )
        } catch (_: Throwable) {}
    }

    /**
     * Starts the paused video again. Uses the site's own player when it has one (YouTube's movie_player),
     * and the <video> element as well. [cb] gets a short report ("pv1,n2,p1": player API found, media elements, paused ones).
     */
    fun playMedia(cb: ((String) -> Unit)? = null) {
        try {
            keepAlive()
            web.evaluateJavascript(
                "(function(){var pv=0,n=0,pp=0;try{var p=document.getElementById('movie_player');" +
                    "if(p&&p.playVideo){p.playVideo();pv=1}}catch(e){}" +
                    "var l=document.querySelectorAll('video,audio');n=l.length;" +
                    "for(var i=0;i<l.length;i++){var m=l[i];if(m.paused&&!m.ended){pp++;" +
                    "try{var r=m.play();if(r&&r.catch)r.catch(function(){})}catch(e){}}}" +
                    "return 'pv'+pv+',n'+n+',p'+pp})()"
            ) { r -> cb?.invoke((r ?: "").trim('"')) }
        } catch (_: Throwable) {}
    }

    fun onHostResume() {
        paused = false
        try { web.onResume() } catch (_: Throwable) {}
        setBgQuality(false)
    }

    /** Tells the YouTube page whether the app is in the background (lowest quality) or on screen again. */
    private fun setBgQuality(on: Boolean) {
        try { web.evaluateJavascript("window.__onairBg&&window.__onairBg(" + on + ")", null) } catch (_: Throwable) {}
    }

    fun release() {
        try { Downloads.incogOpen = false; Downloads.dropIncog() } catch (_: Throwable) {}
        try {
            val u = ucWeb
            if (u != null) {
                if (u === web) { page.removeView(u); web = normalWeb; page.addView(normalWeb, 0, FrameLayout.LayoutParams(-1, -1)) }
                ucDestroy()
            } else ucWipe()
        } catch (_: Throwable) {}
        closeSpeed()
        ui.removeCallbacksAndMessages(null)
        try { io.shutdownNow() } catch (_: Throwable) {}
        try { spin.stop() } catch (_: Throwable) {}
        idleSpr.stop(); barSpr.stop(); focusSpr.stop(); pillSpr.stop(); sheetSpr.stop(); pullSpr.stop()
        ptrSpin?.cancel()
        try { voiceLauncher?.unregister() } catch (_: Throwable) {}
        try { wheel?.free() } catch (_: Throwable) {}
        voiceLauncher = null
        try {
            chrome?.onHideCustomView()
            web.stopLoading()
            web.loadUrl("about:blank")
            page.removeView(web)
            web.removeAllViews()
            web.destroy()
        } catch (_: Throwable) {
        }
    }

    // ------------------------------------------------------------ speed test

    private var speedView: SpeedTestView? = null

    private fun openSpeed() {
        if (speedView != null) return
        hideSheet()
        val v = SpeedTestView(ctx, { k -> t(k) }, { closeSpeed() }, accent)
        v.alpha = 0f
        speedView = v
        addView(v, FrameLayout.LayoutParams(-1, -1))
        v.animate().alpha(1f).setDuration(220).start()
    }

    private fun closeSpeed() {
        val v = speedView ?: return
        speedView = null
        v.release()
        v.animate().cancel()
        removeView(v)
    }

    // ------------------------------------------------------------ web view

    private fun setupWeb() {
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            userAgentString = curUa
            setSupportMultipleWindows(true)
            useWideViewPort = true
            loadWithOverviewMode = true
            setSupportZoom(true)
            builtInZoomControls = true
            displayZoomControls = false
            allowFileAccess = false
            allowContentAccess = false
        }
        try { CookieManager.getInstance().setAcceptThirdPartyCookies(web, true) } catch (_: Throwable) {}
        applyDark()
        web.addJavascriptInterface(Sniff(), "OnairBr")
        // "Play Now" steps: the helper script tells us when it pressed something or when a person has to do a check
        web.addJavascriptInterface(object {
            @JavascriptInterface
            fun verify() { ui.post { if (autoPlay) onVerify() } }

            @JavascriptInterface
            fun clicked() { ui.post { stepCount++; stepClickAt = System.currentTimeMillis() } }

            /** A line for the Play Now flow report (what the helper pressed, or that it found nothing to press). */
            @JavascriptInterface
            fun note(t: String) { ui.post { if (autoPlay) PlayTrace.add("step: " + t.take(80)) } }

            /** The helper pressed a quality button (q > 0): remember which one and on which page. */
            @JavascriptInterface
            fun picked(q: Int, url: String) { ui.post { if (q > 0) { if (q != qCur) dlRetry = 0; qCur = q; qPageUrl = url } } }

            /** The helper pressed a download-style button: if nothing good comes of it soon, go back and try again. */
            @JavascriptInterface
            fun dlStep(isDl: Boolean) {
                ui.post {
                    if (autoPlay && isDl) {
                        PlayTrace.add("download-style button pressed")
                        dlFlow = true
                        dlStepUrl = pageUrl
                        ui.removeCallbacks(dlRun)
                        ui.postDelayed(dlRun, 5000)
                    }
                }
            }

            /** MovieLinkBD "FSL - DOWNLOAD NOW": the page already holds the real file link, so it goes straight to the player (no pressing, no pop-up). */
            @JavascriptInterface
            fun direct(url: String, title: String) {
                ui.post {
                    if (!autoPlay || !(url.startsWith("http://") || url.startsWith("https://"))) return@post
                    PlayTrace.add("direct file link -> player host=" + hostOf(url))
                    autoPlay = false
                    hideSheet()
                    val nm = title.substringAfter(" - ").substringBeforeLast('.').take(100).ifBlank { web.title ?: "" }
                    onPlay(url.substringBefore('#'), pageUrl, curUa, nm)
                }
            }

            /** Every quality the page offers (1080p, 720p, 4K) was tried. */
            @JavascriptInterface
            fun noMoreQ() { ui.post { if (autoPlay) giveUpSite() } }

            /** "Play Now": the helper found no pressable button and the page has no player frame (no video/iframe big enough to tap) - this page can never yield a video, so end this website at once instead of waiting out the ~20 s server watch. Silent: closing the browser lets the JS side try the next source (ppLd(0) -> ppAuto), no report dialog. Not while a download flow is waiting for its file (dlFlow), and never after a video was already found. */
            @JavascriptInterface
            fun noPlayer() {
                ui.post {
                    if (!autoPlay || dlFlow || bestAutoHit() != null || !autoPageStarted) return@post
                    val gen = nudgeGen
                    val hst = hostOf(pageUrl)
                    val lateHost = aggEmbedHost(hst) || hst.contains("anix.") || hst.contains("aniwatch.") || hst.contains("animesuge.") || hst.contains("animelok.")
                    if ((humanShown || (web.title ?: "").contains("Just a moment", true)) && humanSince > 0L && System.currentTimeMillis() - humanSince > 90000L) {
                        PlayTrace.add("human check 90s, moving on"); onClose()
                    } else if (humanShown || (web.title ?: "").contains("Just a moment", true)) {
                        PlayTrace.add("human check: waiting, not giving up")
                        ui.postDelayed({
                            if (gen != nudgeGen || !autoPlay) return@postDelayed
                            if (humanShown) noPlayer() else { reStep(); ui.postDelayed({ tapPlayer(gen) }, 2500) }
                        }, if (noDirect) 4000 else 12000)
                    } else if (lateHost && !noPlayerGrace && (tapAt == 0L || System.currentTimeMillis() - tapAt < 9000L)) {
                        noPlayerGrace = true   // one grace only: tapAt==0 (e.g. no frame to tap) must not loop forever
                        PlayTrace.add("player may still load, waiting once")
                        ui.postDelayed({
                            if (gen != nudgeGen || !autoPlay || dlFlow || bestAutoHit() != null) return@postDelayed
                            val gracePage = pageUrl
                            val graceAt = System.currentTimeMillis()
                            reStep(); tapPlayer(gen)
                            // dead-source deadline: if the grace tap/step produced nothing and the page did not move, move on instead of a second full hunt
                            ui.postDelayed({
                                if (gen == nudgeGen && autoPlay && !dlFlow && !humanShown && bestAutoHit() == null && pageUrl == gracePage && stepClickAt <= graceAt) {
                                    PlayTrace.add("no player after grace, moving on"); onClose()
                                }
                            }, 4000)
                        }, 4000)
                    } else {
                        PlayTrace.add("no player on this page, moving on"); onClose()
                    }
                }
            }

            @JavascriptInterface
            fun armed(): Boolean = autoPlay

            /** Block ads switch for the click-under overlay guard. An explicit user OFF is
                respected even in Play Now; the Kotlin redirect guard still protects resolve. */
            @JavascriptInterface
            fun ads(): Boolean = adsOn || (autoPlay && !adsExplicitOff)

            /** A trusted tap on a visible link/button/form (AD_GUARD_JS): fresh intent,
                so the redirect guard never has to trust the stale hit-test result. */
            @JavascriptInterface
            fun intent(u: String, k: String, label: String, token: String) {
                if (token != intentToken) return
                intentUrl = u.take(2000); intentKind = k; intentLabel = label.lowercase(); intentAt = System.currentTimeMillis()
            }

            /** The hidden page shows a human check (on = true) or it is gone (on = false). */
            @JavascriptInterface
            fun human(on: Boolean) { ui.post { if (autoPlay) humanChange(on) } }
        }, "OnairStep")
        web.setOnScrollChangeListener { _, _, y, _, oy -> onWebScroll(y, oy) }
        try {
            if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                WebViewCompat.addDocumentStartJavaScript(web, SNIFF_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, PAD_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, DESKTOP_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, MEDIA_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, BLOB_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, TAP_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, AD_GUARD_JS.replace("__ONAIR_INTENT_TOKEN__", intentToken), setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, ADB_POPUP_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, AUTO_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, HUMAN_JS, setOf("*"))
                WebViewCompat.addDocumentStartJavaScript(web, YT_JS, setOf("https://www.youtube.com", "https://m.youtube.com", "https://music.youtube.com"))
            }
        } catch (_: Throwable) {
        }

        web.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                try {
                    val uri = request.url
                    if (uri.host == SEARCH_HOST) return searchResponse(uri)
                    if (uri.host == START_HOST) return startResponse(uri.path ?: "")
                    // "AdBlocker detected" detector scripts (CHP Adblock and
                    // friends) never load, on any website: the popup they
                    // would show is the thing Ruposh asked to never see.
                    // Non-main-frame only, so an article about adblockers
                    // still opens. ADB_POPUP_JS is the second net.
                    if (!request.isForMainFrame &&
                        Regex("(?i)(chp[-_]?ad|ads?[-_]?block[-_]?detector|adblock[-_]?detector|anti[-_]?adblock|adblock[-_]?detect)").containsMatchIn(uri.path ?: "")) {
                        return WebResourceResponse("application/javascript", "utf-8", ByteArrayInputStream(ByteArray(0)))
                    }
                    if ((adsOn || autoPlay) && !request.isForMainFrame && isAdHost(uri.host ?: "")) {
                        return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
                    }
                    val u = uri.toString()
                    if (Regex("\\.(vtt|srt|ass|ssa|ttml|dfxp)(\\?|#|$)", RegexOption.IGNORE_CASE).containsMatchIn(u)) {
                        ui.post { addSub(u, "", "", request.requestHeaders?.get("Referer") ?: "") }
                    }
                    if (isMediaUrl(u)) {
                        val ref = request.requestHeaders?.get("Referer") ?: ""
                        note(u, kindOfUrl(u), ref, "")
                    } else if (request.method == "GET" && (request.requestHeaders?.get("Range") ?: "").startsWith("bytes=0-") &&
                        !RANGE_SKIP.containsMatchIn(u)) {
                        // video players ask for a file from its start with a Range header: look at what the server really sends
                        probeRange(u, request.requestHeaders?.get("Referer") ?: "")
                    }
                } catch (_: Throwable) {
                }
                return null // never change other requests, only watch them
            }

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                // buttons of the Onair start page (bookmarks, history, settings, ...)
                val path = request.url.path ?: ""
                if (request.url.host == START_HOST && path.startsWith("/do/") && isStart(pageUrl)) {
                    startAction(path.removePrefix("/do/"), request.url.getQueryParameter("u") ?: "")
                    return true
                }
                if (undercover && !smart && request.isForMainFrame && request.url.host == SEARCH_HOST &&
                    (path.isEmpty() || path == "/") && !(request.url.getQueryParameter("q") ?: "").isBlank()) {
                    val q = request.url.getQueryParameter("q") ?: ""
                    view.post { view.loadUrl("https://www.google.com/search?q=" + URLEncoder.encode(q.trim(), "UTF-8")) }
                    return true
                }
                val s = request.url.scheme ?: ""
                // JavGG / JAV GIGA resolve only: the top frame may stay on the site itself (incl. the
                // javgiga -> javhot redirect) or go to a known embed player, never to an ad/other host
                // (popunder top-navigation hijack). Cloudflare stays allowed so Verify still works.
                if (autoPlay && request.isForMainFrame && (s == "http" || s == "https") && isJavGgGigaHost(hostOf(pageUrl))) {
                    val th = (request.url.host ?: "").lowercase()
                    if (th.isNotEmpty() && !isJavGgGigaHost(th) && !isJavEmbedHost(th) && th != "cloudflare.com" && !th.endsWith(".cloudflare.com")) {
                        PlayTrace.add("javgg/giga top-nav BLOCKED -> " + th)
                        return true
                    }
                }
                // Block ads ON: a page that throws you to another website on its own (no real link tapped) is stopped
                if ((adsOn || autoPlay) && request.isForMainFrame && (s == "http" || s == "https") && !isStart(pageUrl)) {
                    val th = request.url.host ?: ""
                    val ch = hostOf(pageUrl)
                    if (th.isNotEmpty() && ch.isNotEmpty() && siteOf(th) != siteOf(ch)) {
                        val now = System.currentTimeMillis()
                        // Fresh trusted-tap intent (AD_GUARD_JS), never the stale hit-test
                        // result, which keeps naming an old link long after the tap.
                        val freshIntent = intentAt > 0L && now - intentAt < 5000L
                        val realLink = freshIntent && intentKind == "link" && intentUrl == request.url.toString()
                        val formHop = freshIntent && (intentKind == "form" || intentKind == "button") &&
                            intentUrl.isNotEmpty() && siteOf(hostOf(intentUrl)) == siteOf(th)
                        // A button whose label says what it does (download / login / pay ...)
                        // may navigate by script; a play/server button throwing the page to
                        // an unknown site is the popunder shape and stays blocked.
                        val buttonHop = freshIntent && intentKind == "button" &&
                            Regex("download|login|log in|sign in|continue|checkout|pay|get link|open link|verify").containsMatchIn(intentLabel)
                        // "Play Now": the page hop right after the helper pressed a button is wanted, not an ad redirect
                        val stepNav = autoPlay && now - stepClickAt < 8000L
                        // Server-redirect chain off a deliberate tap: shortener, same-site
                        // download wrapper, payment/login bounce. Script hops do not count.
                        val chainHop = request.isRedirect && (now < chainUntil ||
                            (freshIntent && intentUrl.isNotEmpty() && siteOf(hostOf(intentUrl)) == siteOf(ch)))
                        // Verify / sign-in / payment / embed / shortener / download hops
                        // are never ad redirects when a finger or a chain started them.
                        val verifyHop = th == "cloudflare.com" || th.endsWith(".cloudflare.com")
                        val legitHop = verifyHop || (isLegitHop(th, path) &&
                            (request.hasGesture() || freshIntent || chainHop || stepNav))
                        val deliberate = realLink || formHop || buttonHop || legitHop || chainHop
                        // An ad host is never a real destination, even under a click-under
                        // overlay. Everything else cross-site is blocked only when it is a
                        // push host nobody deliberately chose, a hop with no finger at all,
                        // or a script throw after a non-link tap that was not a labelled
                        // action button. Deliberate visible link/button/form/JS hops pass.
                        if (isAdHost(th) || (autoPlay && siteOf(ch) == "animelok.cc") || (!deliberate && !stepNav &&
                            (isPushHost(th) || !request.hasGesture() ||
                                (freshIntent && intentKind == "button" && !autoPlay)))) {
                            if (autoPlay) PlayTrace.add("redirect BLOCKED -> " + th + (if (isAdHost(th)) " [ad host]" else ""))
                            return true
                        }
                        if (deliberate) chainUntil = now + 15000L   // let its redirect chain finish
                    }
                }
                if (s != "http" && s != "https") {
                    // a real tap on an app link (Telegram, WhatsApp, mail, phone, Play Store ...) goes out to that app; adverts and Play Now never do
                    if (!autoPlay && request.hasGesture() && s in setOf("tg", "whatsapp", "mailto", "tel", "sms", "market", "intent")) {
                        try {
                            val it = if (s == "intent") Intent.parseUri(request.url.toString(), Intent.URI_INTENT_SCHEME) else Intent(Intent.ACTION_VIEW, request.url)
                            it.addCategory(Intent.CATEGORY_BROWSABLE)
                            it.component = null
                            it.selector = null
                            it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            ctx.startActivity(it)
                        } catch (_: Throwable) {}
                    }
                    return true   // never load these inside the page
                }
                return false
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                val u = url ?: ""
                if (autoPlay && !isStart(u)) PlayTrace.add("load " + u.substringAfter("://").take(70))
                val gu = guardUrl
                if (gu != null && isStart(u)) {
                    // a home page load left over from the previous tab arrived while the old tab was opening: open the old page again
                    guardUrl = null
                    wipeHistory = false
                    view.stopLoading()
                    view.post { view.loadUrl(gu) }
                    return
                }
                pullBlock = false
                if (errorLoading) errorLoading = false else errorUrl = null
                showTopIdle()
                if (u.substringBefore('#') != pageUrl.substringBefore('#')) clearHits()
                pageUrl = u
                if (!isStart(u) && u != "about:blank") autoPageStarted = true
                if (undercover && u.startsWith("http", true)) { val hh = hostOf(u); if (hh.isNotEmpty()) ucHosts.add(hh) }
                setCollapsed(false)
                if (!isStart(u)) introHome = false
                if (!urlBox.hasFocus()) showUrl()
                refreshUrlUi()
                refreshNav()
                view.evaluateJavascript(SNIFF_JS, null)
                translateOn = prefs.getBoolean("translateEn", translateOn)
                if (isTrProxy(u)) rescueFromProxy(view, u)
                else if (translateOn && !autoPlay && !isStart(u)) {
                    val trUrl = u
                    view.postDelayed({ if (translateOn && !autoPlay && pageUrl == trUrl) try { view.evaluateJavascript(TRANSLATE_JS, null) } catch (_: Throwable) {} }, 1200)
                }
                runStepper(view)
                view.evaluateJavascript(MEDIA_JS, null)
                if (playingFrames.isNotEmpty() || mediaPlaying) {
                    playingFrames.clear()
                    if (mediaPlaying) { mediaPlaying = false; onMedia(false, "Browser") }
                }
                if (isStart(u)) hideVeil() else armVeil()
            }

            override fun onPageFinished(view: WebView, url: String?) {
                if (wipeHistory && !isStart(url ?: "")) return   // the old tab's page finishing late
                if (guardUrl != null && !isStart(url ?: "")) guardUrl = null
                if (wipeHistory && isStart(url ?: "")) {
                    wipeHistory = false
                    view.clearHistory()
                }
                if (errorUrl != null && url != errorUrl) errorUrl = null
                armIdle()
                pageDoneAt = System.currentTimeMillis()
                if (autoPlay) PlayTrace.add("loaded " + hostOf(url ?: "") + " \"" + (view.title ?: "").take(30) + "\"")
                if (autoPlay && !hqSwapDone && hostOf(url ?: "").contains("hqporner")) {
                    val tt = view.title ?: ""
                    if (tt.contains("not found", true) || tt.contains("oops", true)) {
                        val alt = TubeDirect.otherHqHost(url ?: "")
                        if (alt != null) {
                            hqSwapDone = true
                            PlayTrace.add("hqporner: not found here, trying " + hostOf(alt))
                            view.post { view.loadUrl(alt) }
                        }
                    }
                }
                // "Play Now" on JAV websites: the page text is taken from this browser itself (it already passed the Cloudflare check,
                // which a plain network request cannot do) and the video address is read out of it
                if (autoPlay && !noDirect && DirectVideo.supports(url ?: "") && (hits.isEmpty() || TubeDirect.supports(url ?: ""))) {
                    val pt = view.title ?: ""
                    val blocked = pt.contains("just a moment", true) || pt.contains("attention required", true) || pt.contains("moment", true) && pt.length < 20
                    val pg = url ?: ""
                    if (!blocked && domHtmlFor != pg) {
                        domHtmlFor = pg
                        view.evaluateJavascript("(function(){try{return document.documentElement.outerHTML}catch(e){return ''}})()") { r ->
                            try {
                                val html = org.json.JSONTokener(r ?: "").nextValue() as? String ?: ""
                                // HentaiHaven: a series page has no player, so the episode page is opened in this same browser
                                val hhNext = if (html.length > 2000 && autoPlay && hostOf(pg).contains("hentaihaven", true)) TubeDirect.hhEpisodeUrl(pg, html, autoEp) else null
                                if (hhNext != null && hhNext != pg) {
                                    // HentaiHaven, fast: the episode page is also read over the network at once (this browser's cookies go with it),
                                    // so the video address is found while the episode page is still loading in this browser.
                                    // If that reading finds nothing, the episode page below still loads and the normal reading runs there.
                                    val hhUa = curUa
                                    val hhG = dvGen
                                    tvRuns++
                                    tvSince = System.currentTimeMillis()
                                    tvHold = true
                                    Thread {
                                        try {
                                            DirectVideo.run(hhNext, hhUa, { autoPlay && hhG == dvGen }, { t -> ui.post { if (autoPlay && hhG == dvGen) PlayTrace.add(t) } },
                                                { f -> directFound(f.url, f.kind, f.ref, hhG) },
                                                onGone = { ui.post { if (autoPlay && hhG == dvGen && !directStarted) giveUpSite() } })
                                        } catch (_: Throwable) {
                                        } finally {
                                            ui.post { if (tvRuns > 0) tvRuns-- }
                                        }
                                    }.start()
                                    ui.post { if (autoPlay) { PlayTrace.add("hentaihaven: opening the episode page"); view.loadUrl(hhNext) } }
                                    return@evaluateJavascript
                                }
                                if (html.length > 2000 && autoPlay) {
                                    val dvUa = curUa
                                    val dvG2 = dvGen
                                    tvRuns++
                                    tvSince = System.currentTimeMillis()
                                    tvHold = TubeDirect.supports(pg) || DirectVideo.holdsAds(pg)
                                    Thread {
                                        try {
                                            DirectVideo.run(pg, dvUa, { autoPlay && dvG2 == dvGen }, { t -> ui.post { if (autoPlay && dvG2 == dvGen) PlayTrace.add(t) } },
                                                { f -> directFound(f.url, f.kind, f.ref, dvG2) }, html,
                                                onGone = { ui.post { if (autoPlay && dvG2 == dvGen && !directStarted) giveUpSite() } })
                                        } catch (_: Throwable) {
                                        } finally {
                                            ui.post { if (tvRuns > 0) tvRuns-- }
                                        }
                                    }.start()
                                }
                            } catch (_: Throwable) {
                            }
                        }
                    }
                }
                // Playmogo / Dood: when the plain network reading found nothing, the video address is built inside this browser
                // itself (its own cookies and address, exactly like the website's player does it)
                if (autoPlay && DirectVideo.isDoodHost(hostOf(url ?: "")) && doodJsFor != (url ?: "")) {
                    doodJsFor = url ?: ""
                    ui.postDelayed({
                        if (autoPlay && !directStarted && !dvWait && dvFound.isEmpty() && DirectVideo.isDoodHost(hostOf(view.url ?: ""))) {
                            try {
                                view.evaluateJavascript(DOOD_JS) { r ->
                                    try {
                                        val v = org.json.JSONTokener(r ?: "").nextValue() as? String ?: ""
                                        if (v.startsWith("OK|")) {
                                            val p = v.split('|')
                                            if (p.size >= 3 && autoPlay && !directStarted && !dvWait && dvFound.isEmpty()) {
                                                PlayTrace.add("dood: video address built in the browser")
                                                directFound(p[1], "video", p[2])
                                            }
                                        } else if (autoPlay) PlayTrace.add("dood: browser way failed " + v.take(60))
                                    } catch (_: Throwable) {}
                                }
                            } catch (_: Throwable) {}
                        }
                    }, 4000L)
                }
                // Javtiful: its big play button starts the video only when it is pressed from inside the page
                if (autoPlay && hostOf(url ?: "").contains("javtiful", true)) {
                    for (d in longArrayOf(1200L, 4500L, 9000L)) {
                        ui.postDelayed({
                            if (autoPlay) try { view.evaluateJavascript("(function(){var b=document.querySelector('[data-playback-start]');if(b){b.click();return 1}return 0})()", null) } catch (_: Throwable) {}
                        }, d)
                    }
                }
                // "Play Now": the page is really loaded now, so the helper can press its button (the first try may have hit the old blank page)
                runStepper(view)
                if (view.title != "Onair") addHistory(url ?: "", view.title)
                refreshNav()
                view.evaluateJavascript(SNIFF_JS, null)
                view.evaluateJavascript(MEDIA_JS, null)
                view.evaluateJavascript(PAD_JS, null)
                view.evaluateJavascript(DESKTOP_JS, null)
                view.evaluateJavascript(AD_GUARD_JS.replace("__ONAIR_INTENT_TOKEN__", intentToken), null)
                view.evaluateJavascript(ADB_POPUP_JS, null)
                if (isTrProxy(url ?: "")) rescueFromProxy(view, url ?: "")
                else if (translateOn && !autoPlay && !isStart(url ?: "")) view.evaluateJavascript(TRANSLATE_JS, null)
                if (autoPlay && expectCode.isNotEmpty()) {
                    val _ttl = (view.title ?: "") + " " + (url ?: "")
                    val _m = Regex("(?i)\\b(?:\\d{2,4})?([a-z]{2,8})[-_ ]0*(\\d{2,5})(?!\\d)").find(_ttl)
                    val _got = if (_m != null) _m.groupValues[1].lowercase() + "-" + (_m.groupValues[2].toIntOrNull() ?: 0) else ""
                    val _javHost = Regex("(?i)(supjav|missav|javgg|bestjavporn|javtiful|javgiga|jav\\.guru|javmost|kissjav|javhd|javseen|njav)").containsMatchIn(hostOf(url ?: ""))
                    if (_javHost && _got.isNotEmpty() && _got != expectCode && !Regex("(?i)just a moment|attention required").containsMatchIn(_ttl)) {
                        PlayTrace.add("wrong JAV page " + _got + " for " + expectCode + ", moving on"); giveUpSite(); return
                    }
                }
                if (autoPlay) view.evaluateJavascript(HUMAN_JS, null)
                run {
                    val yh = hostOf(url ?: "").lowercase()
                    if (yh == "youtube.com" || yh.endsWith(".youtube.com")) view.evaluateJavascript(YT_JS, null)
                }
                // Hanime: skip the pre-roll ad and restart a video stuck at 0:00 after it (Play Now only, so browsing by hand is untouched)
                if (autoPlay && hostOf(url ?: "").contains("hanime.tv", true)) view.evaluateJavascript(HANIME_JS, null)
                hideVeil()
                finishRefresh()
            }

            // Sites that change the address without loading a new page
            override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
                if (wipeHistory && !isStart(url ?: "")) return   // late news from the old tab
                if (url != null && !url.startsWith("data:")) {
                    pageUrl = url
                    if (!urlBox.hasFocus()) showUrl()
                    refreshUrlUi()
                }
                refreshNav()
                translateOn = prefs.getBoolean("translateEn", translateOn)
                if (url != null && isTrProxy(url)) rescueFromProxy(view, url)
                else if (translateOn && !autoPlay && url != null && !isStart(url)) view.evaluateJavascript(TRANSLATE_JS, null)
            }

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                // -1 is "aborted" (for example a link that turned into a download): not a real error
                if (request.isForMainFrame && error.errorCode != WebViewClient.ERROR_UNKNOWN) {
                    val failed = request.url.toString()
                    if (isTrProxy(failed)) {
                        val orig = trOriginalUrl(failed)
                        if (orig != null) {
                            view.post { try { view.loadUrl(orig) } catch (_: Throwable) {} }
                            return
                        }
                    }
                    if (autoPlay) PlayTrace.add("PAGE ERROR " + error.errorCode + " " + error.description + " " + hostOf(failed))
                    hideVeil()
                    finishRefresh()
                    errorUrl = failed
                    errorLoading = true
                    view.loadDataWithBaseURL(failed, errorHtml(failed), "text/html", "utf-8", failed)
                }
            }
        }

        val cc = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView, newProgress: Int) {
                loadBar.progress(newProgress)
                if (newProgress >= 70) hideVeil()
                val now = newProgress < 100
                if (now != loading) {
                    loading = now
                    reloadBtn.show(if (now) I_CLOSE else I_RELOAD)
                }
            }

            // A link that opens "in a new tab" loads in this same page. Pop-ups nobody tapped are dropped.
            override fun onCreateWindow(view: WebView, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message): Boolean {
                // JavGG / JAV GIGA resolve only: never open a popunder window (their play click fires
                // one and it hijacks the hidden browser); the embed itself plays in-page/in-frame.
                if (autoPlay && (javGgGigaResolve || isJavGgGigaHost(hostOf(pageUrl)))) {
                    PlayTrace.add("javgg/giga popup refused: no popunder windows")
                    return false
                }
                // "Play Now": the helper presses buttons by script (no finger), so a download button that opens its file in a new window
                // (MovieLinkBD \"FSL - DOWNLOAD NOW\") has no user gesture. Within a few seconds of the helper's own click that window is wanted.
                val stepPop = autoPlay && System.currentTimeMillis() - stepClickAt < 8000L
                if (!isUserGesture && !stepPop) {
                    if (autoPlay) PlayTrace.add("popup refused: no finger and no helper click just before")
                    return false
                }
                val tmp = WebView(ctx)
                tmp.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(v: WebView, r: WebResourceRequest): Boolean {
                        val target = r.url.toString()
                        if (adsOn || autoPlay) {   // "Play Now" page is hidden: pop-up ads are always dropped
                            val th = r.url.host ?: ""
                            val ch = hostOf(pageUrl)
                            // Fresh trusted-tap intent, not the stale hit-test result.
                            val freshIntent = intentAt > 0L && System.currentTimeMillis() - intentAt < 5000L
                            val tappedOk = freshIntent && intentKind == "link" && intentUrl == target
                            val legitPop = !autoPlay && freshIntent && (isLegitHop(th, r.url.path ?: "") ||
                                ((intentKind == "form" || intentKind == "button") && intentUrl.isNotEmpty() && siteOf(hostOf(intentUrl)) == siteOf(th)) ||
                                (intentKind == "button" && Regex("download|login|log in|sign in|continue|checkout|pay|get link|open link|verify").containsMatchIn(intentLabel)))
                            if (th.isNotEmpty() && !(th.equals("api.dramacool.rest", true) && ch.contains("dramacool", true)) && ((autoPlay && ch.contains("missav.", true) && siteOf(th) != siteOf(ch)) || (autoPlay && DirectVideo.supports(pageUrl) && siteOf(th) != siteOf(ch)) || isAdHost(th) || (isPushHost(th) && siteOf(th) != siteOf(ch) && !tappedOk && !legitPop) || (siteOf(th) != siteOf(ch) && !tappedOk && !legitPop && !stepPop) || autoPlay && System.currentTimeMillis() - tapAt < 6000L && siteOf(th) != siteOf(ch) || autoPlay && siteOf(th) != siteOf(ch) && (ch.contains("dramacool", true) || ch.contains("kissasian", true) || th.contains("dramacool", true)))) {
                                if (autoPlay) PlayTrace.add("popup BLOCKED -> " + th + (if (isAdHost(th)) " [ad host]" else ""))
                                if (autoPlay && popupRetaps < 2 && (System.currentTimeMillis() - tapAt < 6000L || ch.contains("missav.", true))) {   // MissAV central play opens one popunder: kill it, keep original page, retap capped
                                    popupRetaps++
                                    val g0 = nudgeGen
                                    ui.postDelayed({ if (g0 == nudgeGen && autoPlay && bestAutoHit() == null) tapPlayer(g0) }, 1500L)
                                }
                                ui.post {
                                    try { v.destroy() } catch (_: Throwable) {}
                                }
                                return true
                            }
                        }
                        if (autoPlay) PlayTrace.add("popup opens -> " + target.substringAfter("://").take(70))
                        ui.post {
                            try { v.destroy() } catch (_: Throwable) {}
                            web.loadUrl(target)
                        }
                        return true
                    }
                }
                val transport = resultMsg.obj as WebView.WebViewTransport
                transport.webView = tmp
                resultMsg.sendToTarget()
                return true
            }

            // The page's own full-screen button (its own player) works too
            override fun onShowCustomView(view: View, callback: WebChromeClient.CustomViewCallback) {
                if (customView != null) {
                    callback.onCustomViewHidden()
                    return
                }
                customView = view
                customCb = callback
                view.setBackgroundColor(Color.BLACK)
                this@BrowserOverlay.addView(view, FrameLayout.LayoutParams(-1, -1))
                videoLandscape(true)
            }

            override fun onHideCustomView() {
                val v = customView ?: return
                this@BrowserOverlay.removeView(v)
                baseW = 0
                customView = null
                try { customCb?.onCustomViewHidden() } catch (_: Throwable) {}
                customCb = null
                videoLandscape(false)
            }
        }
        chrome = cc
        web.webChromeClient = cc

        // A link that the page hands to the download manager (video files, .m3u8 served as a file ...)
        web.addJavascriptInterface(object {
            @JavascriptInterface
            fun save(tok: String, dataUrl: String, name: String) {
                if (blobTok.isEmpty() || tok != blobTok) return
                blobTok = ""
                Thread { saveDataUrl(dataUrl, name) }.start()
            }

            @JavascriptInterface
            fun fail(tok: String, why: String) {
                if (blobTok.isEmpty() || tok != blobTok) return
                blobTok = ""
                ui.post { Toast.makeText(ctx, t("dl_failed") + " [" + why.take(12) + "]", Toast.LENGTH_LONG).show() }
            }
        }, "OnairBlob")
        // Any download button on any site (pdf, zip, apk, video ...) opens the "Download file!" box.
        web.setDownloadListener { url, _, disp, mime, _ ->
            if (url.startsWith("data:", true)) {
                blobSrc = ""
                val ttl = web.title ?: "file"
                Thread { saveDataUrl(url, ttl) }.start()
                return@setDownloadListener
            }
            if (url.startsWith("blob:", true)) {
                // a file made inside the page: ask the page for its bytes, then save them
                val tok = java.util.UUID.randomUUID().toString()
                blobTok = tok
                blobSrc = url
                val ttl = web.title ?: "file"
                web.evaluateJavascript(
                    "(function(u,n,k){try{var b=window.__obm&&window.__obm[u];" +
                        "function go(bl){var r=new FileReader();r.onloadend=function(){OnairBlob.save(k,String(r.result),n)};r.onerror=function(){OnairBlob.fail(k,'read')};r.readAsDataURL(bl)}" +
                        "if(b){go(b);return}" +
                        "var x=new XMLHttpRequest();x.open('GET',u);x.responseType='blob';x.onload=function(){go(x.response)};x.onerror=function(){OnairBlob.fail(k,'xhr')};x.send()" +
                        "}catch(e){OnairBlob.fail(k,'js')}})(" +
                        org.json.JSONObject.quote(url) + "," + org.json.JSONObject.quote(ttl) + ",'" + tok + "')", null
                )
                return@setDownloadListener
            }
            if (!url.startsWith("http://", true) && !url.startsWith("https://", true)) {
                Toast.makeText(ctx, t("nodl") + " [" + url.substringBefore(':').take(12) + "]", Toast.LENGTH_LONG).show()
                return@setDownloadListener
            }
            val m = (mime ?: "").lowercase()
            // Some file hosts return application/octet-stream and hide the extension in
            // Content-Disposition (e.g. a signed Cloudflare URL ending in /main).
            val g = try { android.webkit.URLUtil.guessFileName(url, disp, mime) } catch (_: Throwable) { "" }
            val dot = g.lastIndexOf('.')
            val hasExt = dot > 0 && g.length - dot - 1 in 1..5
            val fileExt = if (hasExt) g.substring(dot + 1).lowercase() else ""
            val namedVideo = fileExt in setOf("mp4", "mkv", "m4v", "webm", "mov", "flv", "3gp", "avi", "ts")
            val isVid = m.contains("mpegurl") || (m.startsWith("video/") && !m.contains("mp2t")) || isMediaUrl(url) || namedVideo
            val kind = when {
                m.contains("mpegurl") -> "m3u8"
                isVid -> kindOfUrl(url).ifEmpty { "video" }
                else -> "doc"
            }
            if (autoPlay) PlayTrace.add("download event: mime=" + m + " file=" + g.take(40) + " video=" + isVid + " host=" + hostOf(url))
            if (autoPlay) {
                // "Play Now": a real video file goes straight to the small player; anything else needs the person
                if (isVid) {
                    PlayTrace.add("file is a video -> player")
                    autoPlay = false
                    hideSheet()
                    val nm = (if (hasExt) g.substring(0, dot) else g).take(100).ifBlank { web.title ?: "" }
                    onPlay(url.substringBefore('#'), pageUrl, curUa, nm)
                    return@setDownloadListener
                }
                // a zip / document cannot be played: drop this website at once, the next one is tried
                val archive = fileExt in setOf("zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "apk", "exe", "iso", "pdf", "txt", "doc", "docx", "xls", "xlsx") ||
                    m.contains("zip") || m.contains("rar") || m.contains("x-7z") || m.contains("x-tar") || m.contains("pdf") || m.contains("android.package")
                if (archive) {
                    PlayTrace.add("download is an archive / document, not a video")
                    ui.post { giveUpSite() }
                    return@setDownloadListener
                }
            }
            val h = Hit(url.substringBefore('#'), kind, pageUrl, "")
            if (isVid) {
                note(url, kind, pageUrl, "")
                h.title = (web.title ?: "")
                if (fileExt.isNotBlank() && fileExt != "bin") h.ext = fileExt
            } else {
                // name and type the page / server told us (Content-Disposition, MIME type)
                h.title = (if (hasExt) g.substring(0, dot) else g).take(100)
                if (hasExt && !g.endsWith(".bin", true)) h.ext = fileExt
            }
            showDownload(h)
        }
    }


    @Volatile private var blobTok = ""
    @Volatile private var blobSrc = ""

    /** Saves a file that came as a data: address (or was read out of a blob: address) into Downloads. */
    private fun saveDataUrl(du: String, name0: String) {
        var ok = false
        var why = ""
        try {
            val comma = du.indexOf(',')
            if (!du.startsWith("data:", true) || comma < 0) throw IllegalArgumentException()
            val head = du.substring(5, comma)
            val mime = head.substringBefore(';').lowercase()
            val body = du.substring(comma + 1)
            val bytes = if (head.contains(";base64", true)) android.util.Base64.decode(body, android.util.Base64.DEFAULT)
            else java.net.URLDecoder.decode(body, "UTF-8").toByteArray()
            var ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: ""
            var name = name0.trim()
            val dot = name.lastIndexOf('.')
            if (dot > 0 && name.length - dot - 1 in 1..5) { ext = name.substring(dot + 1).lowercase(); name = name.substring(0, dot) }
            if (ext.isBlank()) ext = "bin"
            val path = Downloads.stage(bytes)
            if (path == null) why = "save" else {
                ok = true
                val nm = name.ifBlank { "file" }
                val ex = ext
                val src = blobSrc
                ui.post {
                    val h = Hit("local:" + path, "doc", pageUrl, nm.take(100))
                    h.ext = ex
                    h.shown = src.ifBlank { "data:" + mime }
                    showDownload(h)
                }
            }
        } catch (e: Throwable) {
            why = "decode:" + (e.javaClass.simpleName)
        }
        if (!ok) ui.post { Toast.makeText(ctx, t("dl_failed") + " [" + why.take(24) + "]", Toast.LENGTH_LONG).show() }
    }

    private fun loadStart() {
        guardUrl = null
        web.loadUrl(START_URL)
    }

    /** Called before a tab is left: the old page stops loading and stops its sound, so it cannot go on talking or change the new tab. */
    private fun leavePage() {
        try { web.stopLoading() } catch (_: Throwable) {}
        try {
            web.evaluateJavascript("(function(){try{document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})}catch(e){}})()", null)
        } catch (_: Throwable) {}
        if (playingFrames.isNotEmpty() || mediaPlaying) {
            playingFrames.clear()
            if (mediaPlaying) { mediaPlaying = false; onMedia(false, "Browser") }
        }
    }

    /** A brand-new tab waits for the home page; late news from the old page must not be taken as the new tab's address. */
    private fun armWipe() {
        wipeHistory = true
        ui.removeCallbacks(wipeOff)
        ui.postDelayed(wipeOff, 1500)
    }
    private val wipeOff = Runnable { wipeHistory = false }

    private fun isStart(u: String): Boolean = u.isEmpty() || u.startsWith("https://$START_HOST")


    // ------------------------------------------------------------ Undercover

    /** Applies the look of the open tab: Undercover tabs are plain black and white and show the search switch. */
    private fun syncIncog() {
        if (baseAccent == 0) baseAccent = accent
        pickWeb()
        val want = if (undercover) textCol() else baseAccent
        val changed = accent != want
        accent = want
        engBtn.visibility = if (undercover) View.VISIBLE else View.GONE
        engBtn.tint(textCol())
        engBtn.glowColor(glowCol())
        try {
            val base = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            val ime = EditorInfo.IME_ACTION_GO
            urlBox.inputType = if (undercover) base or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS else base
            urlBox.imeOptions = if (undercover) ime or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING else ime
        } catch (_: Throwable) {}
        try {
            if (android.os.Build.VERSION.SDK_INT >= 26) {
                val m = if (undercover) View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS else View.IMPORTANT_FOR_AUTOFILL_AUTO
                web.importantForAutofill = m
                urlBox.importantForAutofill = m
            }
        } catch (_: Throwable) {}
        if (!undercover) closeEngineMenu()
        if (changed) applyTheme()
    }

    /** True when this phone's WebView can keep a second, separate set of cookies and logins. */
    private fun ucIsolated(): Boolean = try {
        WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)
    } catch (_: Throwable) { false }

    /** Puts the right page on screen for the open tab: the Undercover page for Undercover tabs, the normal one for the rest. */
    private fun pickWeb() {
        val want: WebView = if (undercover && ucIsolated()) (ucWeb ?: makeUcWeb() ?: normalWeb) else normalWeb
        if (want === web) return
        val old = web
        val idx = page.indexOfChild(old)
        try { old.onPause() } catch (_: Throwable) {}
        try { page.removeView(old) } catch (_: Throwable) {}
        web = want
        if (want === ucWeb && !ucReady) { ucReady = true; setupWeb() }
        try { want.settings.userAgentString = curUa } catch (_: Throwable) {}
        applyDark()
        page.addView(want, if (idx >= 0) idx else 0, FrameLayout.LayoutParams(-1, -1))
        try { want.onResume() } catch (_: Throwable) {}
    }

    private var ucReady = false

    /** Makes the Undercover page with a brand-new profile (a leftover one from an earlier run is deleted first). */
    private fun makeUcWeb(): WebView? {
        return try {
            try { ProfileStore.getInstance().deleteProfile(UC_PROFILE) } catch (_: Throwable) {}
            val w = newWebView()
            WebViewCompat.setProfile(w, UC_PROFILE)   // must come before the page loads anything
            ucWeb = w
            ucReady = false
            w
        } catch (_: Throwable) {
            ucWeb = null
            null
        }
    }

    /** Cookies of the Undercover profile for one address (null = none). Normal cookies are never used here. */
    private fun ucCookie(url: String): String? = try {
        ProfileStore.getInstance().getProfile(UC_PROFILE)?.cookieManager?.getCookie(url)
    } catch (_: Throwable) { null }

    /** The cookies the open tab would send to [url]. */
    private fun cookieNow(url: String): String? =
        if (undercover && ucIsolated()) ucCookie(url) else try { CookieManager.getInstance().getCookie(url) } catch (_: Throwable) { null }

    /** Throws the Undercover page and its whole profile away. */
    private fun ucDestroy() {
        val w = ucWeb ?: return
        ucWeb = null
        ucReady = false
        ucHosts.clear()
        try {
            val p = ProfileStore.getInstance().getProfile(UC_PROFILE)
            p?.cookieManager?.removeAllCookies(null)
            p?.cookieManager?.flush()
            p?.webStorage?.deleteAllData()
        } catch (_: Throwable) {}
        try { w.stopLoading(); w.clearCache(true); w.clearHistory(); w.clearFormData() } catch (_: Throwable) {}
        try { page.removeView(w) } catch (_: Throwable) {}
        try { w.removeAllViews(); w.destroy() } catch (_: Throwable) {}
        ucDeleteProfile(4)
    }

    private fun ucDeleteProfile(tries: Int) {
        try { ProfileStore.getInstance().deleteProfile(UC_PROFILE) } catch (_: Throwable) {
            if (tries > 0) ui.postDelayed({ ucDeleteProfile(tries - 1) }, 1500)
        }
    }

    /** Called after a tab is closed: when no Undercover tab is left, its traces are removed. */
    private fun ucCheckClosed() {
        if (tabs.any { it.incog }) return
        Downloads.incogOpen = false
        try { Downloads.dropIncog() } catch (_: Throwable) {}
        if (ucWeb != null) ucDestroy() else ucWipe()
    }

    /** Removes cookies and storage of the sites opened in Undercover, and clears the page cache. */
    private fun ucWipe() {
        val hosts = ArrayList(ucHosts)
        ucHosts.clear()
        if (hosts.isEmpty()) return
        try {
            val cm = CookieManager.getInstance()
            for (h in hosts) {
                val raw = cm.getCookie("https://$h/") ?: ""
                val names = raw.split(';').map { it.substringBefore('=').trim() }.filter { it.isNotEmpty() }
                val parts = h.split('.')
                val doms = ArrayList<String?>()
                doms.add(null)
                for (k in 0 until parts.size - 1) doms.add("." + parts.subList(k, parts.size).joinToString("."))
                for (n in names) for (d in doms) {
                    cm.setCookie("https://$h/", "$n=; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/" + (if (d != null) "; Domain=$d" else ""))
                }
                try { WebStorage.getInstance().deleteOrigin("https://$h") } catch (_: Throwable) {}
                try { WebStorage.getInstance().deleteOrigin("http://$h") } catch (_: Throwable) {}
            }
            cm.flush()
        } catch (_: Throwable) {}
        try { web.clearCache(true); web.clearFormData() } catch (_: Throwable) {}
    }

    /** First Undercover tab: a short warning (can be turned off). */
    private fun showUcWarning() {
        if (ucDlg != null || prefs.getBoolean("uc_warn_off", false)) return
        try {
            val root = FrameLayout(ctx)
            root.isClickable = true
            root.setBackgroundColor(0x99000000.toInt())
            root.alpha = 0f
            val card = LinearLayout(ctx)
            card.orientation = LinearLayout.VERTICAL
            card.setPadding(dp(20), dp(20), dp(20), dp(12))
            val base = GradientDrawable()
            base.setColor(dlgCol())
            base.cornerRadius = dp(24).toFloat()
            card.background = LayerDrawable(arrayOf<Drawable>(base, glass(24, frost = true)))
            card.isClickable = true
            val ttl = TextView(ctx)
            ttl.text = t("uc")
            ttl.textSize = 18f
            ttl.typeface = Typeface.DEFAULT_BOLD
            ttl.setTextColor(textCol())
            card.addView(ttl, LinearLayout.LayoutParams(-1, -2))
            val body = TextView(ctx)
            body.text = t("uc_warn") + (if (ucIsolated()) "" else "\n\n" + t("uc_warn2"))
            body.textSize = 14f
            body.setTextColor(subCol())
            body.setLineSpacing(0f, 1.15f)
            val bLp = LinearLayout.LayoutParams(-1, -2)
            bLp.topMargin = dp(10)
            bLp.bottomMargin = dp(14)
            card.addView(body, bLp)
            fun close() {
                val r = ucDlg ?: return
                ucDlg = null
                r.animate().alpha(0f).setDuration(120).withEndAction { try { removeView(r) } catch (_: Throwable) {} }.start()
            }
            fun btn(label: String, bold: Boolean, act: () -> Unit) {
                val b = TextView(ctx)
                b.text = label
                b.textSize = 14.5f
                if (bold) b.typeface = Typeface.DEFAULT_BOLD
                b.setTextColor(if (bold) textCol() else subCol())
                b.gravity = Gravity.CENTER
                b.background = if (bold) glass(16, tint = accent) else glass(16)
                pressable(b) { act() }
                val lp = LinearLayout.LayoutParams(-1, dp(46))
                lp.topMargin = dp(8)
                card.addView(b, lp)
            }
            btn(t("uc_ok"), true) { close() }
            btn(t("uc_hide"), false) {
                try { prefs.edit().putBoolean("uc_warn_off", true).apply() } catch (_: Throwable) {}
                close()
            }
            val lp = FrameLayout.LayoutParams(-1, -2, Gravity.CENTER)
            lp.leftMargin = dp(28)
            lp.rightMargin = dp(28)
            root.addView(card, lp)
            addView(root, FrameLayout.LayoutParams(-1, -1))
            ucDlg = root
            root.animate().alpha(1f).setDuration(160).start()
        } catch (_: Throwable) {
            ucDlg = null
        }
    }

    private fun closeEngineMenu() {
        val r = engDlg ?: return
        engDlg = null
        r.animate().alpha(0f).setDuration(120).withEndAction { try { removeView(r) } catch (_: Throwable) {} }.start()
    }

    /** Small box under the address bar: Search (Google) or Smart search. */
    private fun showEngineMenu() {
        if (engDlg != null) { closeEngineMenu(); return }
        try {
            val root = FrameLayout(ctx)
            root.isClickable = true
            root.alpha = 0f
            root.setOnClickListener { closeEngineMenu() }
            val card = LinearLayout(ctx)
            card.orientation = LinearLayout.VERTICAL
            card.setPadding(dp(8), dp(8), dp(8), dp(8))
            val base = GradientDrawable()
            base.setColor(dlgCol())
            base.cornerRadius = dp(20).toFloat()
            card.background = LayerDrawable(arrayOf<Drawable>(base, glass(20, frost = true)))
            card.isClickable = true

            fun row(label: String, selected: Boolean, pickSmart: Boolean) {
                val r = LinearLayout(ctx)
                r.orientation = LinearLayout.HORIZONTAL
                r.gravity = Gravity.CENTER_VERTICAL
                r.setPadding(dp(14), 0, dp(10), 0)
                val tv = TextView(ctx)
                tv.text = label
                tv.textSize = 15f
                tv.setTextColor(textCol())
                if (selected) tv.typeface = Typeface.DEFAULT_BOLD
                r.addView(tv, LinearLayout.LayoutParams(0, -2, 1f))
                if (selected) {
                    val ck = Ico(ctx, I_CHECK)
                    ck.touchFx = false
                    ck.isClickable = false
                    ck.tint(textCol())
                    r.addView(ck, LinearLayout.LayoutParams(dp(30), dp(30)))
                }
                pressable(r) {
                    smart = pickSmart
                    try { prefs.edit().putBoolean("uc_smart", pickSmart).apply() } catch (_: Throwable) {}
                    closeEngineMenu()
                }
                card.addView(r, LinearLayout.LayoutParams(-1, dp(48)))
            }
            row(t("uc_normal"), !smart, false)
            row(t("uc_smart"), smart, true)

            val a = IntArray(2)
            val b = IntArray(2)
            urlPill.getLocationInWindow(a)
            this.getLocationInWindow(b)
            val lp = FrameLayout.LayoutParams(dp(230), -2, Gravity.TOP or Gravity.START)
            lp.leftMargin = (a[0] - b[0]) + dp(4)
            lp.topMargin = (a[1] - b[1]) + urlPill.height + dp(8)
            root.addView(card, lp)
            addView(root, FrameLayout.LayoutParams(-1, -1))
            engDlg = root
            root.animate().alpha(1f).setDuration(140).start()
        } catch (_: Throwable) {
            engDlg = null
        }
    }

    /** Address bar in Undercover: words go to Google or to Onair smart search, as chosen. */
    private fun searchUrl(raw: String): String {
        val u = normalize(raw)
        if (undercover && smart && !raw.trim().startsWith("http", true) && u.startsWith("https://www.google.com/search?q=")) {
            return "https://$SEARCH_HOST/?q=" + URLEncoder.encode(raw.trim(), "UTF-8")
        }
        return u
    }

    private fun normalize(raw: String): String {
        val t = raw.trim()
        if (t.isEmpty()) return ""
        if (t.startsWith("http://", true) || t.startsWith("https://", true)) return t
        val hostLike = !t.contains(' ') && (t.contains('.') || t.startsWith("localhost"))
        return if (hostLike) "https://$t" else "https://www.google.com/search?q=" + URLEncoder.encode(t, "UTF-8")
    }

    private fun go() {
        val u = searchUrl(urlBox.text.toString())
        if (u.isEmpty()) return
        endEdit()
        web.loadUrl(u)
    }

    private fun focusUrl() {
        urlBox.requestFocus()
        try {
            val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.showSoftInput(urlBox, InputMethodManager.SHOW_IMPLICIT)
        } catch (_: Throwable) {
        }
    }

    private fun endEdit() {
        urlBox.clearFocus()
        try {
            val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(windowToken, 0)
        } catch (_: Throwable) {
        }
    }

    // ------------------------------------------------------------ smooth loading (veil over the page)

    /** A page is loading: if it takes more than a moment, soften the page with a veil and a small spinner. */
    private fun armVeil() {
        // The dark loading screen with the spinner is switched off: the page is always visible while it loads.
    }

    private fun revealVeil() {
        veil.animate().cancel()
        if (veil.visibility != View.VISIBLE) {
            veil.alpha = 0f
            veil.visibility = View.VISIBLE
        }
        spin.start()
        veil.animate().alpha(1f).setDuration(200).start()
    }

    private fun hideVeil() {
        ui.removeCallbacks(showVeil)
        ui.removeCallbacks(dropVeil)
        if (veil.visibility != View.VISIBLE) return
        veil.animate().cancel()
        veil.animate().alpha(0f).setDuration(300).withEndAction {
            if (veil.alpha <= 0.01f) {
                veil.visibility = View.GONE
                spin.stop()
            }
        }.start()
    }

    // ------------------------------------------------------------ address bar and buttons

    private fun onUrlFocus(focus: Boolean) {
        if (focus) {
            urlBox.setText(if (isStart(pageUrl)) "" else if (hostOf(pageUrl) == SEARCH_HOST) shownOf(pageUrl) else pageUrl)
            urlBox.post { urlBox.selectAll() }
            navWrap.visibility = View.GONE
            showTopIdle()
            setCollapsed(false)
            focusSpr.to(1f)      // the address pill springs open
        } else {
            navWrap.visibility = if (hideBar()) View.GONE else View.VISIBLE
            showUrl()
            focusSpr.to(0f)
        }
        urlPill.background = pillBg(focus)
        refreshUrlUi()
        refreshClear()
    }

    /** When not typing, only the site name is shown (clean, like modern browsers). */
    private fun showUrl() {
        urlBox.setText(if (isStart(pageUrl)) "" else shownOf(pageUrl))
    }

    /** Address bar text: the site name, or the searched words on the Onair smart search page. */
    private fun shownOf(u: String): String {
        if (hostOf(u) == SEARCH_HOST) return try { Uri.parse(u).getQueryParameter("q") ?: "" } catch (_: Throwable) { "" }
        return hostOf(u).removePrefix("www.")
    }

    private fun refreshUrlUi() {
        val secure = pageUrl.startsWith("https://", true) && !isStart(pageUrl) && hostOf(pageUrl) != SEARCH_HOST
        lockIco.show(if (secure && !urlBox.hasFocus()) I_LOCK else I_SEARCH)
        reloadBtn.visibility = if (urlBox.hasFocus()) View.GONE else View.VISIBLE
    }

    private fun refreshClear() {
        clearBtn.visibility = if (urlBox.hasFocus() && urlBox.text.isNotEmpty()) View.VISIBLE else View.GONE
    }

    /** The bottom bar is hidden only on the first home page; a home page of a new tab (or after browsing) has it. */
    private fun hideBar(): Boolean = isStart(pageUrl) && introHome

    private fun refreshNav() {
        navBack.alpha = if (web.canGoBack()) 1f else 0.3f
        navFwd.alpha = if (web.canGoForward()) 1f else 0.3f
        // home page: no "..." button, and see-through page so the glass bars have no blank band behind them
        navMore.visibility = if (hideBar()) View.GONE else View.VISIBLE
        navWrap.visibility = if (hideBar()) View.GONE else View.VISIBLE
        web.setBackgroundColor(if (isStart(pageUrl) || hostOf(pageUrl) == SEARCH_HOST) Color.TRANSPARENT else bgCol())
    }

    // ------------------------------------------------------------ found videos

    private val rangeSeen = java.util.Collections.synchronizedSet(HashSet<String>())
    private val rangePool = Executors.newFixedThreadPool(2)

    /** Asks the server for just 2 bytes of the address and reads its answer type; a real video is added to the list. */
    private fun probeRange(u0: String, ref: String) {
        val key = u0.substringBefore('#')
        if (!key.startsWith("http", true)) return
        if (rangeSeen.size > 400) rangeSeen.clear()
        if (!rangeSeen.add(key)) return
        rangePool.execute {
            var c: HttpURLConnection? = null
            try {
                c = URL(key).openConnection() as HttpURLConnection
                c.connectTimeout = 6000
                c.readTimeout = 6000
                c.instanceFollowRedirects = true
                c.setRequestProperty("User-Agent", curUa)
                c.setRequestProperty("Range", "bytes=0-1")
                if (ref.isNotEmpty()) c.setRequestProperty("Referer", ref)
                val ck = try { CookieManager.getInstance().getCookie(key) } catch (_: Throwable) { null }
                if (!ck.isNullOrEmpty()) c.setRequestProperty("Cookie", ck)
                val code = c.responseCode
                val ct = (c.contentType ?: "").lowercase()
                val total = (c.getHeaderField("Content-Range") ?: "").substringAfterLast('/').trim().toLongOrNull()
                    ?: c.contentLengthLong
                if (code == 200 || code == 206) {
                    if (ct.contains("mpegurl")) note(key, "m3u8", ref, "")
                    else if (ct.contains("dash+xml")) note(key, "mpd", ref, "")
                    else if (ct.startsWith("video/") && !ct.contains("mp2t") && !ct.contains("iso.segment") &&
                        (total < 0 || total >= 1_000_000L)) note(key, "video", ref, "")
                }
            } catch (_: Throwable) {
            } finally {
                try { c?.disconnect() } catch (_: Throwable) {}
            }
        }
    }

    /**
     * A video address found directly by DirectVideo (safe to call from any thread): it is the real video, so it starts at once
     * (no waiting for the hidden page). The first address is the best one (list with qualities first).
     */
    private val dvFound = ArrayList<Triple<String, String, String>>()
    private var dvWait = false
    private var dvGen = 0

    /** DirectVideo gives all the addresses of a page together: the one with the best qualities (1080p, then 720p ...) is played. */
    private fun directFound(url: String, kind: String, ref: String, gen: Int = dvGen) {
        ui.post {
            if (!autoPlay || directStarted || gen != dvGen) return@post
            dvFound.add(Triple(url, kind, ref))
            if (dvWait) return@post
            dvWait = true
            ui.postDelayed({ dvChoose(gen) }, 250)
        }
    }

    private fun dvChoose(gen: Int = dvGen) {
        val list = ArrayList(dvFound)
        dvFound.clear()
        dvWait = false
        if (!autoPlay || directStarted || gen != dvGen || list.isEmpty()) return
        dvChoosing = true
        if (list.size == 1) { dvStart(list[0], gen); return }
        // permanent: a master playlist (m3u8m) plays at once — ExoPlayer adapts quality in-player;
        // scoring fetches only when no master exists (quality pick must never delay a found video)
        val master = list.firstOrNull { it.second == "m3u8m" }
        if (master != null) { PlayTrace.add("direct master at once, no quality wait"); dvStart(master, gen); return }
        val ua = curUa
        Thread {
            val sc = IntArray(list.size)
            val ths = list.mapIndexed { i, f ->
                Thread {
                    try {
                        // a plain mp4 file has no playlist to read: when its quality is already known, use it at once instead of downloading up to 900 KB of the file itself
                        val known = TubeDirect.qualityOf(f.first)
                        if (f.second == "video" && known > 0) {
                            sc[i] = known * 10
                        } else {
                            val txt = DirectVideo.fetch(f.first, f.third, ua) ?: ""
                            var mx = 0; var n = 0
                            for (m in Regex("RESOLUTION=(\\d+)x(\\d+)").findAll(txt)) {
                                val w = m.groupValues[1].toIntOrNull() ?: continue
                                val ht = m.groupValues[2].toIntOrNull() ?: continue
                                mx = max(mx, min(w, ht)); n++
                            }
                            sc[i] = max(mx, TubeDirect.qualityOf(f.first)) * 10 + n
                        }
                    } catch (_: Throwable) {}
                }.also { it.start() }
            }
            // Ruposh 2026-12-17 (JavGG MISM-220): quality scoring must never hold playback hostage —
            // 1.2 s total deadline, then the best-known (master first) plays at once; quality settles in-player
            val dvDeadline = System.currentTimeMillis() + 1200L
            for (t in ths) try { t.join(maxOf(1L, dvDeadline - System.currentTimeMillis())) } catch (_: Throwable) {}
            for (i in list.indices) if (sc[i] == 0) sc[i] = TubeDirect.qualityOf(list[i].first) * 10 + if (list[i].second == "m3u8m") 5 else 0
            var best = 0
            for (i in list.indices) if (sc[i] > sc[best]) best = i
            ui.post {
                PlayTrace.add("direct qualities: " + sc.joinToString(",") { (it / 10).toString() + "p/" + (it % 10) } + " -> #" + (best + 1))
                dvStart(list[best], gen)
            }
        }.start()
    }

    private fun dvStart(f: Triple<String, String, String>, gen: Int = dvGen) {
        dvChoosing = false
        if (!autoPlay || directStarted || gen != dvGen) return
        addHit(f.first, f.second, f.third, "")
        val h = hits.firstOrNull { it.url == f.first.substringBefore('#') } ?: return
        directStarted = true
        autoPlay = false
        PlayTrace.add("play direct: " + h.kind + " " + hostOf(h.url).take(30))
        play(h)
    }

    /** Safe to call from any thread. */
    private fun note(url: String, kind: String, ref: String, title: String) {
        ui.post { addHit(url, kind, ref, title) }
    }

    private fun addHit(url0: String, kind: String, ref: String, title: String) {
        val url = url0.substringBefore('#')
        if (!url.startsWith("http", true)) return
        // fake address like https://www.mp4 (page script junk): the "host" is a file extension, never a real video
        val _hh = hostOf(url)
        if (_hh.isEmpty() || !_hh.contains('.') || Regex("\\.(mp4|m3u8|m4v|webm|mkv|mpd)$", RegexOption.IGNORE_CASE).containsMatchIn(_hh)) return
        if (isGuideVideo(url)) return   // 1DM guide clip: never a detected video
        val vague = kind.isEmpty() || kind == "video" || kind == "file"
        val old = hits.firstOrNull { it.url == url }
        if (old != null) {
            if (old.kind == "m3u8" && kind == "m3u8m") old.kind = kind
            if ((old.kind == "video" || old.kind == "file") && !vague) old.kind = kind
            if (old.ref.isEmpty() && ref.isNotEmpty()) old.ref = ref
            return
        }
        if (hits.size >= 80) hits.removeAt(hits.size - 1)
        val pageTitle = web.title ?: ""
        val nh = Hit(url, if (kind.isEmpty()) "video" else kind, ref, pageTitle.ifBlank { title })
        hits.add(0, nh)
        if (autoPlay) PlayTrace.add("video seen: " + nh.kind + " " + hostOf(url).take(30) + (if (isAdHost(hostOf(url))) " [ad host]" else ""))
        refreshPill()
        if (autoPlay && autoSince == 0L) autoSince = System.currentTimeMillis()   // first hit of this server/page starts the plain-playlist timer
        if (autoPlay && !autoPending) {
            autoPending = true
            ui.postDelayed({ autoPlayNow() }, if ((nh.kind == "m3u8" || nh.kind == "mpd") && (hostOf(pageUrl).contains("anix.") || hostOf(pageUrl).contains("aniwatch.") || hostOf(pageUrl).contains("animesuge."))) 150 else 700)
        }
        if (sheet.visibility == View.VISIBLE && sheetMode == SM_VIDEOS) fillSheet(false)
        // if the page did not tell the video's sizes by itself, look into the playlist a moment later
        ui.postDelayed({ probe(nh) }, 1200)
    }

    /** The real sizes of a video: "1920x1080,1280x720". Nothing is ever guessed. */
    private fun addRes(url: String, text: String) {
        val h = hits.firstOrNull { it.url == url } ?: return
        var changed = false
        for (m in DIM_RE.findAll(text)) {
            val w = m.groupValues[1].toIntOrNull() ?: continue
            val ht = m.groupValues[2].toIntOrNull() ?: continue
            if (w < 16 || ht < 16 || w > 16000 || ht > 16000) continue
            val pr = Pair(w, ht)
            if (!h.dims.contains(pr)) {
                h.dims.add(pr)
                changed = true
            }
        }
        if (!changed) return
        refreshPill()
        if (sheet.visibility == View.VISIBLE && sheetMode == SM_VIDEOS) fillSheet(false)
    }

    /** For an HLS link: read the start of its playlist once, to learn the qualities it offers. */
    private fun probe(h: Hit) {
        if (h.probed || h.dims.isNotEmpty()) return
        if (h.kind != "m3u8" && h.kind != "m3u8m") return
        h.probed = true
        val url = h.url
        val ref = h.ref.ifBlank { pageUrl }
        val agent = curUa
        val cookie = cookieNow(url)
        try {
            io.execute {
                var text = ""
                try {
                    val c = URL(url).openConnection() as HttpURLConnection
                    c.connectTimeout = 6000
                    c.readTimeout = 6000
                    c.setRequestProperty("User-Agent", agent)
                    if (ref.startsWith("http", true)) c.setRequestProperty("Referer", ref)
                    if (!cookie.isNullOrEmpty()) c.setRequestProperty("Cookie", cookie)
                    if (c.responseCode in 200..299) {
                        val buf = ByteArray(65536)
                        var n = 0
                        c.inputStream.use { ins ->
                            while (n < buf.size) {
                                val got = ins.read(buf, n, buf.size - n)
                                if (got < 0) break
                                n += got
                            }
                        }
                        text = String(buf, 0, n, Charsets.UTF_8)
                    }
                    c.disconnect()
                } catch (_: Throwable) {
                }
                val joined = RES_RE.findAll(text).joinToString(",") { it.groupValues[1] + "x" + it.groupValues[2] }
                if (joined.isNotEmpty()) ui.post { addRes(url, joined) }
            }
        } catch (_: Throwable) {
        }
    }

    @Volatile private var autoPlay = false
    private var autoTitle = ""   // caller-named playback (Sports match), wins over the page title
    private var javGgGigaResolve = false   // this Play Now session opened a JavGG / JAV GIGA page: no popunder windows at all
    private var directStarted = false   // a video found by DirectVideo already started
    private var hqSwapDone = false      // HQporner: the other host name was already tried after a "not found" page
    private var tvRuns = 0              // how many DirectVideo page readings are still running
    private var tvSince = 0L            // when the last one started
    private var tvHold = false          // the page is a big video website (its real video is read from the page)
    private var dvChoosing = false      // the best quality is being picked
    private var domHtmlFor = ""   // the page address whose text was already handed to DirectVideo
    private var doodJsFor = ""     // Playmogo / Dood page address whose video address was already built inside this browser
    private var autoSince = 0L
    private var autoPending = false
    private var autoSeason = 0
    private var autoEp = 0
    private var autoQ = 0
    private var autoAud = ""       // "dub": the person chose the dubbed audio; the DUB server of the page is pressed before any video is accepted
    private var autoAudNo = ""     // message when no DUB server works (already in the app language)
    private var skipUrls: Set<String> = emptySet()   // video addresses that turned out to be adverts
    private var pageTokens: List<String> = emptyList()   // the title words of the opened page address (beautiful-girlfriend-2026-... -> beautiful, girlfriend)
    private var dubDone = false    // the Dub step is over (nothing more to press)
    private var dubHave = false    // at least one DUB server was pressed on this page
    private var dubBusy = false    // the page is being asked right now
    private var dubTries = 0
    private var dubReadyAt = 0L
    private var dubT0 = 0L
    private var stepCount = 0
    private var stepClickAt = 0L   // when the "Play Now" helper last pressed a button (its next page hop is allowed)
    // download-style pages (MovieLinkBD): quality order 1080p -> 720p -> 4K, go back and press again when a page is a dead end
    private val qFailed = ArrayList<Int>()   // qualities that did not give a video
    private var qCur = 0                     // quality being tried now
    private var qPageUrl = ""                // the page where the quality button was pressed
    private var dlStepUrl = ""               // the page where the last download button was pressed
    private var dlRetry = 0                  // times the same quality was pressed again after a dead end
    private var dlFlow = false               // a download-style button was pressed (the page needs more time)
    private var dlWaitSince = 0L               // when the current page-load wait started (capped at 120s per phase, 2026-12-05)
    private var stepBonus = 0                // extra helper steps allowed after a retry
    @Volatile private var pageDoneAt = 0L
    private val dlRun = Runnable { deadEnd() }

    fun inDlFlow(): Boolean = autoPlay && dlFlow

    /** "Play Now": the hidden page is still doing something (loading, pressing buttons, seeing videos) - it is not stuck yet. */
    fun working(): Boolean = autoPlay && !humanShown && android.os.SystemClock.uptimeMillis() - PlayTrace.lastAt < 12000L

    private var humanShown = false   // a human check is on the hidden page; the person is asked to do it

    /** "Play Now": a human check appeared (the person is asked to pass it) or it is gone (the hidden work goes on). */
    private fun humanChange(on: Boolean) {
        if (on == humanShown) return
        humanShown = on
        humanSince = if (on) System.currentTimeMillis() else 0L
        // clearance cookies must reach the shared jar at once so the JS
        // direct fetch (same UA) can reuse them without another verify
        try { CookieManager.getInstance().flush() } catch (_: Throwable) {}
        PlayTrace.add("human check " + (if (on) "appeared" else "gone"))
        ui.removeCallbacks(serverRun)
        ui.removeCallbacks(dlRun)
        if (!on) { dubT0 = System.currentTimeMillis(); dubTries = 0; ui.postDelayed(serverRun, 12000L); ui.postDelayed({ if (autoPlay) { reStep(); ui.postDelayed({ tapPlayer() }, 2500) } }, 800) }   // check passed: press steps again
        onHuman(on)
    }

    /** "Play Now": this website cannot give a playable video - it is dropped and the next one is tried. */
    private fun giveUpSite() {
        PlayTrace.add("GIVE UP this website")
        ui.removeCallbacks(dlRun)
        autoPlay = false
        dlFlow = false
        dlWaitSince = 0L
        onVerify()
    }

    /** The last download button gave no video (wrong page, popup blocked ...). */
    private fun deadEnd() {
        if (!autoPlay) return
        val now = System.currentTimeMillis()
        // the page is still loading / has only just loaded: give it a moment —
        // but CAPPED (2026-12-05): a page that never reaches progress 100
        // re-posted dlRun every 1.5s forever (a 12.6-hour session was seen).
        // After 120s per phase, fall through to the dead-end handling below.
        if (web.progress < 100 || now - pageDoneAt < 4500L) {
            if (dlWaitSince == 0L) dlWaitSince = now
            if (now - dlWaitSince > 120_000L) { dlWaitSince = 0L; PlayTrace.add("page load wait capped at 120s, treating as dead end") }
            else { ui.postDelayed(dlRun, 1500); return }
        } else dlWaitSince = 0L
        if (bestAutoHit() != null) { dlWaitSince = 0L; return }
        stepBonus += 3
        if (dlRetry < 2) {
            dlRetry++
            PlayTrace.add("no file came after the download button: retry " + dlRetry)
            val moved = pageUrl.substringBefore('#') != dlStepUrl.substringBefore('#')
            if (moved && web.canGoBack()) {
                web.goBack()
                ui.postDelayed({ reStep() }, 1500)
            } else reStep()
            dlWaitSince = 0L
            ui.removeCallbacks(dlRun)
            ui.postDelayed(dlRun, 9000)
            return
        }
        // this quality did not work: the next one (1080p -> 720p -> 4K)
        if (qCur > 0 && !qFailed.contains(qCur)) qFailed.add(qCur)
        PlayTrace.add("quality " + qCur + "p gave no file, trying the next quality")
        if (qPageUrl.isEmpty()) { giveUpSite(); return }
        dlRetry = 0
        dlWaitSince = 0L
        ui.removeCallbacks(dlRun)
        ui.postDelayed(dlRun, 12000)
        web.loadUrl(qPageUrl)
    }

    private fun reStep() {
        if (!autoPlay) return
        if (System.currentTimeMillis() - stepClickAt < 2500L) return   // the page already pressed its button by itself
        try { web.evaluateJavascript(RESET_JS, null) } catch (_: Throwable) {}
        runStepper(web)
    }

    private var expectCode = ""   // JAV code this page must be (wrong-code page never plays)
    private var humanSince = 0L
    private var noDirect = false         // JAVair MISM channel: no page-text shortcut, the server buttons are pressed in the preferred order
    private var serverTry = 0          // how many times "Play Now" switched to another server on this page
    private var backupHit: Hit? = null  // the best video seen on a server that was left: kept so a later empty list does not lose it
    private var serversNone = false    // true when this page has no other server to try (or all were tried)
    private var serverChecked = false  // the page was asked once whether it has other servers
    private val serverRun = Runnable { serverWatch() }

    /** Dub chosen: until a DUB server was pressed (or none exists) no video of the page is accepted. True = the Dub step is still working. */
    private fun dubGate(): Boolean {
        if (autoAud.isEmpty() || dubDone || !autoPlay) return false
        if (dubHave) return System.currentTimeMillis() < dubReadyAt   // AnimeLok: language button pressed by interval after Multi; do not accept default-track video before it lands
        if (humanShown) return true   // Cloudflare first: never give up the chosen audio during the check
        if (dubBusy) return true
        if (web.progress < 100 && System.currentTimeMillis() - dubT0 < 15000L) return true   // page still loading: its server rows are not there yet
        askDub()
        return true
    }

    /** Presses the next DUB server of the page (the first one, or the next one when the one before gave no video). */
    private fun askDub() {
        dubBusy = true
        try {
            web.evaluateJavascript(AUDIO_JS.replace("__LANG__", autoAud)) { r ->
                ui.post {
                    if (!autoPlay || dubDone) { dubBusy = false; return@post }
                    when (r) {
                        "\"1\"" -> {
                            dubBusy = false
                            dubHave = true
                            if (autoAud != "dub" && autoAud != "sub") dubReadyAt = System.currentTimeMillis() + 9000L
                            PlayTrace.add("pressed DUB server")
                            hits.clear()
                            refreshPill()
                            ui.removeCallbacks(serverRun)
                            ui.postDelayed(serverRun, 16000)
                            ui.postDelayed({ tapPlayer() }, 2500)
                            ui.postDelayed({ tapPlayer() }, 9500)
                        }
                        "\"2\"" -> {
                            dubBusy = false
                            dubHave = true
                            PlayTrace.add("DUB server already on")
                            ui.removeCallbacks(serverRun)
                            ui.postDelayed(serverRun, 16000)
                        }
                        else -> {
                            dubTries++
                            if (humanShown) { ui.postDelayed({ if (autoPlay && !dubDone) askDub() else dubBusy = false }, 3000) } else if (!dubHave && dubTries < 6 && System.currentTimeMillis() - dubT0 < 30000L) {
                                // the server rows may not be on the page yet: ask again
                                ui.postDelayed({ if (autoPlay && !dubDone) { askDub() } else { dubBusy = false } }, 1500)
                            } else {
                                dubBusy = false
                                dubDone = true
                                PlayTrace.add("chosen audio not on this site, next source")
                                try { if (autoAudNo.isNotBlank()) Toast.makeText(ctx, autoAudNo, Toast.LENGTH_LONG).show() } catch (_: Throwable) {}
                                ui.removeCallbacks(serverRun)
                                giveUpSite()
                            }
                        }
                    }
                }
            }
        } catch (_: Throwable) { dubBusy = false; dubDone = true }
    }

    /** "Play Now": on a page that has no video yet, press the next plain step (episode, quality, fast download). At most 6 steps. */
    // Kora (robotiva) channel picker: the player page auto-loads the FIRST channel
    // (beIN Sport 1, Arabic) and has no ?ch= URL parameter, so the English
    // channel is only reachable by pressing its .btn-server button.
    // The Worker link addresses the wanted channel with &ci= (the API-order
    // button index); the script falls back to a TNT/English name match,
    // then the first button, and never re-clicks the active one.
    private val KORA_JS = """
// Kora (robotiva) channel picker: the player page auto-loads the FIRST channel
// (beIN Sport 1, Arabic) and has no ?ch= URL parameter, so the English
// channel is only reachable by pressing its .btn-server button.
// The Worker link addresses the wanted channel with &ch=<ch>&ci=<idx>&cn=<name>.
// Match by the EXACT channel NAME first (final review 2026-12-05): the page
// can render EXTRA buttons the API never lists (live test 17:30: the page
// showed "beIN Sport 1", "beIN Sport 1 V", "TNT 1" while the API returns
// only 2 channels) — so the API-order ci is NOT the button order, and
// clicking button[ci] picks the wrong channel (TNT 1's ci=1 lands on
// "beIN Sport 1 V"). The name match is exact (normalised), so "beIN Sport 1"
// never matches "beIN Sport 1 V". Fall back to ci, then a TNT/English name
// match, then the first button. Never re-click the already-active button.
(function(){
try{
if(window.__oaKora)return;window.__oaKora=1;
if(!/kora\.html/i.test(location.pathname))return;
var ci=/[?&]ci=([0-9]+)/.exec(location.search);
var wantCi=ci?+ci[1]:-1;
var cnm=/[?&]cn=([^&]+)/.exec(location.search);
var wantName=cnm?decodeURIComponent(cnm[1]).replace(/\+/g,' ').toLowerCase().replace(/\s+/g,' ').trim():'';
var norm=function(s){return String(s||'').toLowerCase().replace(/\s+/g,' ').trim()};
var n=0;
var t=setInterval(function(){
  n++;
  var bs=[].slice.call(document.querySelectorAll('.btn-server'));
  if(!bs.length){if(n>60){clearInterval(t);try{OnairStep.note('kora: no server buttons')}catch(x){}}return}
  clearInterval(t);
  var pick=null;
  if(wantName){for(var i=0;i<bs.length;i++){if(norm(bs[i].textContent)===wantName){pick=bs[i];break}}}
  if(!pick&&wantCi>=0&&bs[wantCi])pick=bs[wantCi];
  if(!pick){for(var i=0;i<bs.length;i++){var tx=(bs[i].textContent||'').toLowerCase();if(/tnt|english/.test(tx)){pick=bs[i];break}}}
  if(!pick)pick=bs[0];
  if(!pick)return;
  if(/active/.test(pick.className||''))return;   // already playing this channel: leave it alone
  try{OnairStep.note('kora: switching to '+(pick.textContent||'').trim().slice(0,30))}catch(x){}
  pick.click();
},400);
}catch(e){}
})();
    """

    private fun runStepper(v: WebView) {
        if (autoPlay && !humanShown && stepCount >= 6 + stepBonus) PlayTrace.add("step limit reached (" + stepCount + ")")
        if (!autoPlay || humanShown || stepCount >= 6 + stepBonus) return
        // Kora (robotiva) channel picker: press the wanted server button while Play Now is active.
        // The script itself guards re-runs, so it is safe to evaluate on every stepper run.
        try { val u = v.url ?: ""; if (u.contains("kora.html", true)) v.evaluateJavascript(KORA_JS, null) } catch (_: Throwable) {}
        val js = STEP_JS.replace("__S__", autoSeason.toString()).replace("__E__", autoEp.toString()).replace("__Q__", autoQ.toString())
            .replace("__X__", qFailed.joinToString(",", "[", "]"))
        ui.postDelayed({
            if (autoPlay && bestAutoHit() == null) try { v.evaluateJavascript(js, null) } catch (_: Throwable) {}   // ad / non-playable hits must not block the steps
        }, 300)
    }

    private fun slugTokens(u: String): List<String> {
        val seg = try { Uri.parse(u).pathSegments.lastOrNull().orEmpty().lowercase() } catch (_: Throwable) { "" }
        val stop = setOf("hindi", "uncut", "indian", "series", "short", "film", "watch", "online", "full", "episode", "season", "part", "movie", "video",
            "adult", "telugu", "tamil", "malayalam", "kannada", "bengali", "bangla", "primeshots", "hotshots", "webseries", "hdrip", "web")
        return seg.split('-', '_').filter { it.length >= 4 && it.all { c -> c in 'a'..'z' } && it !in stop }.take(3)
    }

    /** The video address carries the title of the page (just4funvid.online/67/Beautiful_Girlfriend/index.m3u8): that one is the real video, not an advert. */
    private fun titleMatch(h: Hit): Boolean {
        if (pageTokens.isEmpty()) return false
        val n = h.url.lowercase().filter { it.isLetterOrDigit() }
        return pageTokens.all { n.contains(it) }
    }

    /** The videos that may be started by themselves: no page downloads, advert hosts, preview clips or adverts already met. A video named like the page comes first and alone. */
    private fun candidates(): List<Hit> {
        // gamerxyt/HubCloud download pages embed an lh3.googleusercontent.com
        // PREVIEW video: sniffing it made the player try it (HTTP 403, header
        // retries, ~19-26 s wasted per quality) and blocked the stepper from
        // ever pressing FSL/Pixel/10Gbps. Reject that preview ONLY in this
        // download-page context (dlFlow, or the page/referrer is a known
        // file-host gateway) — a googleusercontent video that is the real
        // video on any other site is untouched.
        val dlCtx = dlFlow || listOf("gamerxyt", "hubcloud", "kdlinks", "katdrama", "gdflix", "gdxfiles").any { pageUrl.contains(it, true) }
        val c = hits.filter { h -> h.ext.isEmpty() && h.kind != "file" && !isAdHost(hostOf(h.url)) && !isClipUrl(h.url) && h.url.substringBefore('#') !in skipUrls &&
            !(hostOf(h.url).equals("lh3.googleusercontent.com", true) && (dlCtx || listOf("gamerxyt", "hubcloud", "kdlinks").any { h.ref.contains(it, true) })) }
        val m = c.filter { titleMatch(it) }
        return if (m.isNotEmpty()) m else c
    }

    /** The video to start by itself: a full HLS playlist first, then other playlists, then plain video files. Page downloads (pdf, zip...) never. */
    private fun bestAutoHit(): Hit? {
        var best: Hit? = null
        var bs = -1
        for (h in candidates()) {
            val rank = when (h.kind) { "m3u8m" -> 4; "m3u8", "mpd" -> 3; else -> 2 }
            val sc = rank * 10000 + (h.dims.maxOfOrNull { shortSide(it) } ?: 0)
            if (sc > bs) { bs = sc; best = h }
        }
        return best
    }

    /** A link that lists real qualities (4K, 1080p ...) is the real video, not an advert or a trailer. */
    private fun qualityHit(): Hit? {
        var best: Hit? = null
        var bs = -1
        for (h in candidates()) {
            // a plain video file (mp4...) that shows a real resolution is the real video too (not on download-style pages)
            val q = h.kind == "m3u8m" || ((h.kind == "m3u8" || h.kind == "mpd") && h.dims.isNotEmpty()) || (!dlFlow && h.dims.isNotEmpty())
            if (!q) continue
            val sc = (if (h.kind == "m3u8m") 10000 else 0) + (h.dims.maxOfOrNull { shortSide(it) } ?: 0)
            if (sc > bs) { bs = sc; best = h }
        }
        return best
    }

    /** No good video after a while: press the next server button of the page (up to 3 times), then start over with a clean list. */
    private fun serverWatch() {
        if (!autoPlay) return
        if (dubGate()) { ui.removeCallbacks(serverRun); ui.postDelayed(serverRun, 1500); return }
        if (qualityHit() != null && !(noDirect && serverTry == 0)) return
        // a plain playlist (m3u8 / mpd) from a real video host is already a playable video: start it instead of hopping to another server
        val ready = bestAutoHit()
        // KatDrama/HubCloud download chain (2026-12-15): the 20 s server watch
        // fired while the stepper was still walking kdlinks -> HubCloud ->
        // gamerxyt -> FSL; with the preview video rejected there was no hit,
        // so it gave up / hung instead of letting the download flow finish.
        // dlRun/deadEnd own the retry + quality ladder; just wait here.
        if (ready == null && dlFlow) { ui.removeCallbacks(serverRun); ui.postDelayed(serverRun, 4000L); return }
        // (a plain video file without a shown resolution is started too: the player can play any video link, so it is not left waiting while other servers are tried)
        // JAVair (noDirect): media sniffed before any server button is pressed can be the page's common/promo video, not the channel video — press the server first
        if (ready != null && !(noDirect && serverTry == 0)) {
            autoPlay = false
            PlayTrace.add("play ready video: " + ready.kind + " " + hostOf(ready.url).take(30))
            play(ready)
            return
        }
        // Dub chosen and the DUB server gave no video: the next DUB server is pressed, not a SUB one
        if (autoAud.isNotEmpty() && dubHave && !dubDone) { if (!dubBusy) askDub(); return }
        if (serverTry == 0 && web.progress < 100) { ui.postDelayed(serverRun, 1500); return }   // page still loading: its server buttons are not there yet
        if (serverTry >= 3) { giveUpServers(); return }
        try {
            web.evaluateJavascript(SERVER_JS.replace("__D__", "1")) { r ->
                ui.post {
                    if (!autoPlay) return@post
                    if (r == "\"1\"") {
                        serverTry++
                        PlayTrace.add("pressed server button #" + serverTry)
                        if (!noDirect || serverTry > 1) bestAutoHit()?.let { backupHit = it }   // do not lose a video that was already found on the server being left (JAVair: never the pre-server hit)
                        hits.clear(); autoSince = 0L   // plain-playlist timer restarts for the new server's hits
                        refreshPill()
                        ui.removeCallbacks(serverRun)
                        ui.postDelayed(serverRun, 16000)
                        // after a server button the player still waits for a real tap on its play button (it sits in another website's frame):
                        // one tap, then the same tap again 7 seconds later (some players, e.g. Supjav, start only on the second tap)
                        ui.postDelayed({ tapPlayer() }, 2500)
                        ui.postDelayed({ tapPlayer() }, 9500)
                    } else giveUpServers()
                }
            }
        } catch (_: Throwable) { giveUpServers() }
    }

    private var centreTaps = 0      // blind centre taps this session (capped: they can hit an advert layer)
    private var popupRetaps = 0     // retaps after a blocked popup this session (capped: no tap/popup loop)
    private var noPlayerGrace = false   // the one late-player grace wait was already used this session
    private var autoPageStarted = true  // this session's page has started loading (never tap the previous source's page)

    /** Aggregator embed hosts (the PP_SRV players) plus their label sites: their player often needs a real tap and may load late. */
    private fun aggEmbedHost(h: String): Boolean {
        val x = h.lowercase()
        return listOf("vidcore.", "vidzen.", "vidsrc", "vidlink.", "videasy.", "vidfast.", "vidking.", "vidqueen.", "vidzee.", "vidbolt.", "vidy.", "framextv.", "way2movies.", "cinemaos.", "zxcstream.", "xpass.", "mapple.", "multiembed.", "primesrc.", "2embed.", "cinesrc.", "ythd.", "cinejoy.", "nightflix.", "koddo.", "yuppow.", "123moviehouse.", "movie9free.", "67movies.").any { x.startsWith(it) || x.contains("." + it) }
    }

    // finds the big player frame of the page and returns its middle as "x,y" in screen pixels of the page view ("" = none)
    private val PLAYER_POS_JS = """
(function(){try{
var best=null,ba=0;
var bad=/sponsor|advert|banner|popunder|pop-under|smartpop|whitetrafsa|mavrtracktor|trafsa|adsterra|exoclick|propeller|onclickads|popads|popcash/i;
var adSz=[[728,90],[468,60],[320,50],[300,250],[336,280],[300,600],[160,600],[320,480],[250,250],[200,200]];
[].slice.call(document.querySelectorAll('iframe,video')).forEach(function(e){var r=e.getBoundingClientRect();if(!(r.width>80&&r.height>45))return;if(r.width>innerWidth*1.6||r.height>innerHeight*1.6)return;try{var cs=getComputedStyle(e);if(cs.display==='none'||cs.visibility==='hidden'||parseFloat(cs.opacity)<0.1)return}catch(x){}
var idc=((e.id||'')+' '+(e.className||'')+' '+(e.title||'')+' '+(e.getAttribute('aria-label')||'')).toLowerCase(),hint=idc+' '+String(e.src||'').toLowerCase();
if(bad.test(hint)||/(^|[^a-z])ads?([^a-z]|$)/.test(idc))return;
var isAdSz=adSz.some(function(s){return Math.abs(r.width-s[0])<3&&Math.abs(r.height-s[1])<3});
if(isAdSz)return;
var a=r.width*r.height,ratio=r.width/r.height;
if(ratio<1.15)a*=0.25;else if(ratio>2.8)a*=0.5;
if(/player|video|embed|watch/.test(hint))a*=4;
if(e.tagName==='VIDEO')a*=2;
if(a>ba){ba=a;best=e}});
if(!best)return '';
best.scrollIntoView({block:'center'});
var r=best.getBoundingClientRect(),d=window.devicePixelRatio||1;
return Math.round(Math.max(10,Math.min(innerWidth-10,r.left+r.width/2))*d)+','+Math.round(Math.max(10,Math.min(innerHeight-10,r.top+r.height/2))*d);
}catch(e){return ''}})()
"""

    private var nudgeGen = 0

    /** "Play Now": a player on the opened page often needs several real taps on its play button (and some waiting) before the video address shows up.
     *  The taps stop as soon as a video address is found. Hanime gets one earlier tap (its page loads in ~1 s, the first tap starts the
     *  pre-roll ad, and the stream address is sniffed while the ad runs); the other taps stay the same. */
    private fun startNudges(hanime: Boolean = false) {
        val g = ++nudgeGen
        val times = if (hanime) longArrayOf(1800L, 3500L, 7500L, 11500L, 16000L) else longArrayOf(3500L, 7500L, 11500L, 16000L)
        for (ms in times) {
            ui.postDelayed({ if (g == nudgeGen && autoPlay && bestAutoHit() == null) tapPlayer(g) }, ms)
        }
    }

    /** "Play Now": one real finger tap in the middle of the player, so its play button starts (page scripts cannot press a button inside another website's frame). */
    private var tapAt = 0L   // when the helper last tapped the player with a finger
    private fun tapPlayer(gen: Int = nudgeGen) {
        if (!autoPlay || humanShown || qualityHit() != null || bestAutoHit() != null || gen != nudgeGen || !autoPageStarted) return
        try {
            web.evaluateJavascript(PLAYER_POS_JS) { r ->
                ui.post {
                    if (!autoPlay || humanShown || qualityHit() != null || bestAutoHit() != null || gen != nudgeGen || !autoPageStarted) return@post
                    val now = System.currentTimeMillis()
                    val p = (r ?: "").trim('"').split(',')
                    if (p.size != 2) {
                        val hst = hostOf(pageUrl)
                        val centreHost = aggEmbedHost(hst) || hst.contains("anix.") || hst.contains("aniwatch.") || hst.contains("animesuge.") || hst.contains("animelok.")
                        if (centreHost && centreTaps < 2 && web.width > 0 && web.height > 0 && now - tapAt > 3500L) {
                            centreTaps++
                            PlayTrace.add("no player frame, tapping page centre")
                            tapAt = now
                            val cx = web.width / 2f
                            val cy = web.height * 0.42f
                            val t = SystemClock.uptimeMillis()
                            val dn = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, cx, cy, 0)
                            web.dispatchTouchEvent(dn); dn.recycle()
                            ui.postDelayed({
                                val t2 = SystemClock.uptimeMillis()
                                val up = MotionEvent.obtain(t2 - 60, t2, MotionEvent.ACTION_UP, cx, cy, 0)
                                try { web.dispatchTouchEvent(up) } catch (_: Throwable) {}
                                up.recycle()
                            }, 60)
                        } else PlayTrace.add("no player frame found to tap")
                        return@post
                    }
                    val x = p[0].toFloatOrNull() ?: return@post
                    val y = p[1].toFloatOrNull() ?: return@post
                    if (x <= 0f || y <= 0f || x > web.width || y > web.height) return@post
                    if (now - tapAt < 1200L) return@post   // no rapid re-tap: a popup/retap loop cannot spin faster than this
                    PlayTrace.add("finger tap on player " + x.toInt() + "," + y.toInt())
                    tapAt = now
                    val t = SystemClock.uptimeMillis()
                    val dn = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, x, y, 0)
                    web.dispatchTouchEvent(dn); dn.recycle()
                    ui.postDelayed({
                        val t2 = SystemClock.uptimeMillis()
                        val up = MotionEvent.obtain(t2 - 60, t2, MotionEvent.ACTION_UP, x, y, 0)
                        try { web.dispatchTouchEvent(up) } catch (_: Throwable) {}
                        up.recycle()
                    }, 60)
                }
            }
        } catch (_: Throwable) {}
    }

    /** No other server to try: the old behaviour (start the best link there is) takes over. */
    private var frameTried = false   // the player frame was already opened directly once for this website

    // the address of the biggest player frame of the page ("" = none)
    private val FRAME_SRC_JS = """
(function(){try{var best='',ba=0;
var bad=/sponsor|advert|banner|popunder|pop-under|smartpop|whitetrafsa|mavrtracktor|trafsa|adsterra|exoclick|propeller|onclickads|popads|popcash|doubleclick|googlesyndication/i;
var adSz=[[728,90],[468,60],[320,50],[300,250],[336,280],[300,600],[160,600],[320,480],[250,250],[200,200]];
[].slice.call(document.querySelectorAll('iframe')).forEach(function(f){var r=f.getBoundingClientRect(),s=f.getAttribute('data-src')||f.getAttribute('data-lazy-src')||f.src||'';if(!/^https?:/i.test(s)||!(r.width>160&&r.height>90))return;if(r.width>innerWidth*1.6||r.height>innerHeight*1.6)return;try{var cs=getComputedStyle(f);if(cs.display==='none'||cs.visibility==='hidden'||parseFloat(cs.opacity)<0.1)return}catch(x){}
var idc=((f.id||'')+' '+(f.className||'')+' '+(f.title||'')+' '+(f.getAttribute('aria-label')||'')).toLowerCase(),hint=idc+' '+s.toLowerCase();
if(bad.test(hint)||/(^|[^a-z])ads?([^a-z]|$)/.test(idc))return;
var ph=/player|video/.test(idc)||/\/(embed|player|watch|e|v|vv)\//.test(s.toLowerCase())||/sexjavhd|findjav|sadie-shop|missav\.guide|mostplayer/.test(s.toLowerCase()),ratio=r.width/r.height;
if(adSz.some(function(z){return Math.abs(r.width-z[0])<3&&Math.abs(r.height-z[1])<3}))return;
if(ratio<1.25&&!ph)return;
var a=r.width*r.height;if(ph)a*=4;if(a>ba){ba=a;best=s}});
return best}catch(e){return ''}})()
"""

    /** Last try for a page whose player sits in another frame: open that frame's address as the page itself, so its play button and video link can be reached. */
    private fun openPlayerFrame(early: Boolean = false): Boolean {
        if (frameTried || !autoPlay || !autoPageStarted) return false
        frameTried = true
        val gen = nudgeGen
        try {
            web.evaluateJavascript(FRAME_SRC_JS) { r ->
                ui.post {
                    if (gen != nudgeGen || !autoPlay) return@post   // a newer source owns the page now
                    val src = try { (org.json.JSONTokener(r ?: "").nextValue() as? String) ?: "" } catch (_: Throwable) { "" }
                    if (src.isBlank() || isAdHost(hostOf(src))) {
                        if (early) { frameTried = false; PlayTrace.add("no player frame yet, waiting") }   // early look only: never kill a source whose player may still load
                        else giveUpServers()
                        return@post
                    }
                    if (bestAutoHit() != null) return@post   // a video arrived while looking: do not navigate away from it
                    PlayTrace.add("opening the player frame directly: " + hostOf(src))
                    serverTry = 3
                    serversNone = false
                    centreTaps = 0; noPlayerGrace = false
                    hits.clear(); autoSince = 0L; refreshPill()
                    val ref = web.url ?: ""
                    try { web.loadUrl(src, mapOf("Referer" to ref)) } catch (_: Throwable) { if (early) frameTried = false else giveUpServers(); return@post }
                    ui.removeCallbacks(serverRun)
                    ui.postDelayed({ tapPlayer(gen) }, 4000)
                    ui.postDelayed({ tapPlayer(gen) }, 11000)
                    ui.postDelayed(serverRun, 14000)
                }
            }
        } catch (_: Throwable) { frameTried = false; return false }
        return true
    }

    private fun giveUpServers() {
        if (autoPlay && hits.isEmpty() && openPlayerFrame()) return
        serversNone = true
        PlayTrace.add("no other server to try")
        if (hits.isEmpty()) backupHit?.let { hits.add(0, it); refreshPill() }
        if (autoPlay && !autoPending && hits.isNotEmpty()) {
            autoPending = true
            autoSince = 0L
            ui.post { autoPlayNow() }
        }
        // Nothing found on any server: report the failure instead of sitting silently
        // (prefetch: the channel shows the verify box and retries; Play Now: the page is revealed)
        if (autoPlay && hits.isEmpty()) onVerify()
    }

    private fun autoPlayNow() {
        autoPending = false
        if (!autoPlay || visibility != View.VISIBLE || sheet.visibility == View.VISIBLE) return
        if (dubGate()) { autoPending = true; ui.postDelayed({ autoPlayNow() }, 800); return }
        // big video websites: the real video is read from the page itself (no advert in front of it): the videos the page plays by itself
        // (often an advert first) wait until that reading is done, 15 s at most
        val qEarly = qualityHit()
        if (qEarly != null && !(noDirect && serverTry == 0)) {
            autoPlay = false
            PlayTrace.add("play video with qualities: " + qEarly.kind + " " + hostOf(qEarly.url).take(30))
            play(qEarly)
            return
        }
        if ((tvRuns > 0 || dvChoosing || dvWait) && tvHold && System.currentTimeMillis() - tvSince < 15000L) {
            autoPending = true
            ui.postDelayed({ autoPlayNow() }, 400)
            return
        }
        // a link with real qualities is the real video: start it at once
        // JAVair (noDirect): before the first server press, a sniffed link can be the page's common/promo video — wait for the server embed
        val q = qualityHit()
        if (q != null && noDirect && serverTry == 0 && autoSince > 0L && System.currentTimeMillis() - autoSince > 12000L) {
            autoPlay = false
            PlayTrace.add("play quality video after server wait: " + q.kind + " " + hostOf(q.url).take(30))
            play(q)
            return
        }
        if (q != null && !(noDirect && serverTry == 0)) {
            autoPlay = false
            PlayTrace.add("play video with qualities: " + q.kind + " " + hostOf(q.url).take(30))
            play(q)
            return
        }
        // a plain playlist (m3u8/mpd) seen for a while IS the video even if its quality list never arrives
        // (Anix/Case Closed: m3u8 seen, probe gave no dims, server-hopping outlived the JS sniff cap)
        val ready = bestAutoHit()
        if (ready != null && (ready.kind == "m3u8" || ready.kind == "mpd") && !dlFlow &&
            !(noDirect && serverTry == 0) && ((hostOf(pageUrl).contains("anix.") || hostOf(pageUrl).contains("aniwatch.") || hostOf(pageUrl).contains("animesuge.")) || (autoSince > 0L && System.currentTimeMillis() - autoSince > 2500L))) {
            autoPlay = false
            PlayTrace.add("play plain playlist (no quality list): " + ready.kind + " " + hostOf(ready.url).take(30))
            play(ready)
            return
        }
        // not yet: the quality list may still be coming, or another server may give it
        if (!serversNone) {
            if (!serverChecked && System.currentTimeMillis() - autoSince >= 4500L) {
                serverChecked = true
                try {
                    web.evaluateJavascript(SERVER_JS.replace("__D__", "0")) { r -> ui.post { if (r != "\"1\"") giveUpServers() } }
                } catch (_: Throwable) { giveUpServers() }
            }
            autoPending = true
            ui.postDelayed({ autoPlayNow() }, 500)
            return
        }
        // JAVair pre-server hit must not slip through giveUpServers (autoSince=0): wait the same 12 s, then play
        if (noDirect && serverTry == 0) {
            if (autoSince == 0L) autoSince = System.currentTimeMillis()
            if (System.currentTimeMillis() - autoSince <= 12000L) {
                autoPending = true
                ui.postDelayed({ autoPlayNow() }, 500)
                return
            }
        }
        val h = bestAutoHit() ?: return
        // a plain video file may be an advert or trailer: give the real playlist (m3u8) a little more time to show up
        if (h.kind != "m3u8" && h.kind != "m3u8m" && h.kind != "mpd" && System.currentTimeMillis() - autoSince < 2500L) {
            autoPending = true
            ui.postDelayed({ autoPlayNow() }, 500)
            return
        }
        autoPlay = false
        PlayTrace.add("play best video: " + h.kind + " " + hostOf(h.url).take(30))
        play(h)
    }

    private fun clearHits() {
        hits.clear()
        subs.clear()
        refreshPill()
        hideSheet()
    }

    private fun t(key: String): String = labels[key] ?: defLabels[key] ?: key

    private fun shortSide(d: Pair<Int, Int>): Int = min(d.first, d.second)

    private fun qLabel(s: Int): String = if (s >= 2160) "4K" else s.toString() + "p"

    /** The qualities known for one video, best first (for example 1080, 720, 480). */
    private fun heights(h: Hit): List<Int> = h.dims.map { shortSide(it) }.distinct().sortedDescending()

    private fun bestQuality(): String {
        var best = 0
        for (h in hits) for (d in h.dims) best = max(best, shortSide(d))
        return if (best <= 0) "" else qLabel(best)
    }

    // #24: the floating pill covered episode buttons and never left. It now shows
    // briefly when the found-count changes, then dismisses itself; the badge on the
    // videos button remains, and tapping it still opens the list any time.
    private var pillShownCount = -1
    private val pillHide = Runnable {
        pillSpr.to(0f)
        ui.postDelayed({ if (pillSpr.target == 0f) pill.visibility = View.GONE }, 400)
    }

    private fun refreshPill() {
        if (hits.isEmpty()) {
            ui.removeCallbacks(pillHide)
            pillShownCount = -1
            pill.visibility = View.GONE
            pillSpr.snap(0f)
            badge.visibility = View.GONE
            navVideos.steady(0f)
            navVideos.tint(textCol())
            return
        }
        val n = hits.size
        var txt = if (n == 1) t("found1") else t("found").replace("{n}", n.toString())
        val q = bestQuality()
        if (q.isNotEmpty()) txt += "  ·  " + q
        pill.text = "▶\uFE0E  " + txt
        badge.text = if (n > 99) "99+" else n.toString()
        badge.visibility = View.VISIBLE
        navVideos.tint(accent)
        navVideos.steady(0.85f)
        if (n != pillShownCount) {
            pillShownCount = n
            if (sheet.visibility == View.VISIBLE) return   // #24: never over an open sheet; badge still updates
            pill.visibility = View.VISIBLE
            pillSpr.snap(0f)
            pillSpr.to(1f)
            navVideos.pop()
            ui.removeCallbacks(pillHide)
            ui.postDelayed(pillHide, 6000)   // #24: auto-dismiss; a new find re-shows it
        }
    }

    private fun showSheet(mode: Int) {
        if (mode == SM_VIDEOS && hits.isEmpty()) return
        ui.removeCallbacks(pillHide); pillHide.run()   // #24: pill never floats over an open sheet
        sheetMode = mode
        when (mode) {
            SM_VIDEOS -> fillSheet(true)
            SM_MENU -> fillMenu()
            SM_TABS -> {
                saveTab()
                fillTabs()
            }
            SM_DOWNLOADS -> fillDownloads()
            else -> fillSaved(mode)
        }
        sheet.animate().cancel()
        panel.animate().cancel()
        if (sheet.visibility != View.VISIBLE) {
            sheetSpr.snap(dp(90).toFloat())
            sheet.visibility = View.VISIBLE
        }
        sheetSpr.tune(420f, 36f)
        sheetSpr.to(0f)   // an interrupted hide turns around smoothly, keeping its speed
    }

    private fun hideSheet() {
        if (sheet.visibility != View.VISIBLE) return
        sheet.animate().cancel()
        panel.animate().cancel()
        sheetSpr.tune(560f, 46f)
        sheetSpr.to(dp(90).toFloat())
    }

    /** Sheet position from its spring: the panel slides, the dark backdrop fades with it. */
    private fun applySheetY(v: Float) {
        val d = dp(90).toFloat()
        panel.translationY = max(0f, v)
        sheet.alpha = (1f - v / d).coerceIn(0f, 1f)
        if (sheetSpr.target > 0f && v >= d * 0.96f && sheet.visibility == View.VISIBLE) sheet.visibility = View.GONE
    }

    // ------------------------------------------------------------ bars that hide while scrolling

    private fun armIdle() {
        ui.removeCallbacks(idleRun)
        if (!idleHidden && kb == 0) ui.postDelayed(idleRun, 2000)
    }

    private fun hideTopIdle() {
        if (idleHidden) return
        if (isStart(pageUrl) || errorUrl != null) return
        if (urlBox.hasFocus() || sheet.visibility == View.VISIBLE || wheelRoot != null ||
            pullActive || refreshing || findBar.visibility == View.VISIBLE) {
            ui.postDelayed(idleRun, 2000)      // busy right now: try again a bit later
            return
        }
        idleHidden = true
        idleSpr.to(1f)
    }

    /** Brings the top buttons back (new page, scroll, touch, or typing finished). */
    private fun showTopIdle() {
        ui.removeCallbacks(idleRun)
        ui.removeCallbacks(touchBack)
        if (!idleHidden) return
        idleHidden = false
        idleSpr.to(0f)
        armIdle()
    }

    private fun setCollapsed(b: Boolean) {
        dirAcc = 0f
        if (collapsed == b) return
        collapsed = b
        barSpr.to(if (b) 1f else 0f)
    }

    /** Scrolling down hides the bottom bar and shrinks the address pill; scrolling up (or reaching the top) brings them back. */
    private fun onWebScroll(y: Int, oldY: Int) {
        if (idleHidden) {
            if (kb == 0 && abs(y - oldY) > dp(4)) showTopIdle()
        } else armIdle()
        if (urlBox.hasFocus() || sheet.visibility == View.VISIBLE || wheelRoot != null || pullActive || refreshing) return
        if (y <= dp(10)) {
            setCollapsed(false)
            return
        }
        val dy = (y - oldY).toFloat()
        if (dy * dirAcc < 0f) dirAcc = 0f
        dirAcc += dy
        if (dirAcc > dp(28)) setCollapsed(true) else if (dirAcc < -dp(18)) setCollapsed(false)
    }

    /** The "videos found" pill (it also follows the keyboard height). */
    private fun applyBars() {
        val f = pillSpr.value
        pill.alpha = f.coerceIn(0f, 1f)
        pill.translationY = kb + (1f - f) * dp(16)
        val sc = 0.94f + 0.06f * f
        pill.scaleX = sc
        pill.scaleY = sc
    }

    /** Top bar: close button melts away and the address pill shrinks to the middle. */
    private fun applyTop() {
        val c = barSpr.value.coerceIn(0f, 1f)   // spring overshoot must not push capsules past the edge
        val fx = focusSpr.value
        val k = 1f - 0.2f * c
        // same small size for both bars: the address bar sticks to the far left, the buttons to the far right
        urlPill.pivotX = 0f
        urlPill.pivotY = urlPill.height / 2f
        urlPill.scaleX = k
        urlPill.scaleY = k
        urlPill.translationX = -dp(48) * c
        val sm = if (hideAddressBar) 0.94f else 1f      // Show section: slim, minimal capsule
        actions.pivotX = actions.width.toFloat()
        actions.pivotY = actions.height / 2f
        val asc = if (hideAddressBar) 1f else k * sm
        actions.scaleX = asc
        actions.scaleY = asc
        actions.translationX = 0f
        if (hideAddressBar) {
            newCell.scaleX = k; newCell.scaleY = k
            navMore.scaleX = k; navMore.scaleY = k
        }
        val h = idleSpr.value
        bar.translationY = -dp(6) * c - (bar.height + dp(14)) * h
        loadBar.translationY = -dp(6) * c - (bar.height + dp(14)) * h
        bar.visibility = if (h > 0.98f) View.INVISIBLE else View.VISIBLE     // hidden bar must not catch touches
        val a = ((1f - c) * (1f - fx)).coerceIn(0f, 1f)
        closeBtn.alpha = a
        val cs = (0.6f + 0.4f * a) * sm
        closeBtn.scaleX = cs
        closeBtn.scaleY = cs
        closeBtn.visibility = if (hideAddressBar) View.GONE else if (a < 0.02f) View.INVISIBLE else View.VISIBLE
    }

    /** Width of the top-right capsule: 3 buttons normally, 2 in the Show section. */
    private fun actionsWidth(): Int = if (hideAddressBar) -1 else dp(96)

    /** Address pill widens into the space of the close button while typing. */
    private fun applyFocus() {
        val fx = focusSpr.value
        val cl = closeBtn.layoutParams as LinearLayout.LayoutParams
        cl.width = (dp(34) * (1f - fx)).toInt().coerceAtLeast(0)
        closeBtn.layoutParams = cl
        val pl = urlPill.layoutParams as LinearLayout.LayoutParams
        pl.leftMargin = (dp(8) * (1f - fx)).toInt().coerceAtLeast(0)
        urlPill.layoutParams = pl
        val al = actions.layoutParams as LinearLayout.LayoutParams
        al.width = if (hideAddressBar) -1 else (actionsWidth() * (1f - fx)).toInt().coerceAtLeast(0)
        al.leftMargin = if (hideAddressBar) 0 else (dp(8) * (1f - fx)).toInt().coerceAtLeast(0)
        actions.layoutParams = al
        actions.alpha = (1f - fx).coerceIn(0f, 1f)
        actions.visibility = if (fx >= 0.99f) View.GONE else View.VISIBLE
    }

    // ------------------------------------------------------------ pull to refresh

    private fun pullHit(v: View, x: Float, y: Float): Boolean {
        if (v.visibility != View.VISIBLE) return false
        val r = Rect()
        v.getHitRect(r)
        return r.contains(x.toInt(), y.toInt())
    }

    /** Decides if a downward drag at the top of the page is a pull (then the page takes the touch from the web view). */
    private fun pullIntercept(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                pDownX = e.x
                pDownY = e.y
                pullActive = false
                pullArmed = !refreshing && !pullBlock && customView == null && !urlBox.hasFocus() &&
                    veil.visibility != View.VISIBLE &&
                    !pullHit(pill, e.x, e.y) && !pullHit(findBar, e.x, e.y) &&
                    !web.canScrollVertically(-1)
            }
            MotionEvent.ACTION_POINTER_DOWN -> if (!pullActive) pullArmed = false
            MotionEvent.ACTION_MOVE -> if (pullArmed && !pullActive) {
                val dy = e.y - pDownY
                val dx = e.x - pDownX
                if (dy > pSlop && dy > abs(dx) * 1.3f) {
                    if (web.canScrollVertically(-1) || pullBlock) {
                        pullArmed = false
                    } else {
                        beginPull(e)
                        return true
                    }
                } else if (dy < -pSlop || abs(dx) > pSlop * 2f) {
                    pullArmed = false
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> pullArmed = false
        }
        return false
    }

    private fun beginPull(e: MotionEvent) {
        pullActive = true
        pullHaptic = false
        pVt?.recycle()
        pVt = VelocityTracker.obtain()
        pVt?.addMovement(e)
        pullSpr.stop()
        ptr.visibility = View.VISIBLE
        parent?.requestDisallowInterceptTouchEvent(true)
    }

    private fun pullTouch(e: MotionEvent): Boolean {
        if (!pullActive) return false
        pVt?.addMovement(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_MOVE -> {
                val raw = max(0f, e.y - pDownY - pSlop)
                val m = dp(160).toFloat()
                val y = m * raw / (raw + m)          // the page follows the finger, then gets heavier
                pullSpr.snap(y)
                val armed = y >= dp(64)
                if (armed && !pullHaptic) buzz(this)
                pullHaptic = armed
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                var vy = 0f
                pVt?.let {
                    it.computeCurrentVelocity(1000)
                    vy = it.yVelocity
                }
                pVt?.recycle()
                pVt = null
                pullActive = false
                if (e.actionMasked == MotionEvent.ACTION_UP && pullSpr.value >= dp(64)) startRefresh(vy)
                else pullSpr.to(0f, vy)   // lets go with the finger's own speed
            }
        }
        return true
    }

    private fun startRefresh(vy: Float) {
        refreshing = true
        refreshT0 = SystemClock.uptimeMillis()
        pullSpr.to(dp(56).toFloat(), vy)
        ptrSpin?.cancel()
        val from = ptr.rotation
        val a = ValueAnimator.ofFloat(from, from + 360f)
        a.duration = 900L
        a.interpolator = LinearInterpolator()
        a.repeatCount = ValueAnimator.INFINITE
        a.addUpdateListener { ptr.rotation = it.animatedValue as Float }
        ptrSpin = a
        a.start()
        ui.removeCallbacks(refreshEnd)
        ui.postDelayed(refreshEnd, 15000L)   // safety: never spin forever
        if (web.url == null) finishRefresh() else try { web.reload() } catch (_: Throwable) { finishRefresh() }
    }

    /** The page finished (or failed): stop the spinner, but keep it visible for a moment so it never just flashes. */
    private fun finishRefresh() {
        if (!refreshing) return
        val wait = 700L - (SystemClock.uptimeMillis() - refreshT0)
        ui.removeCallbacks(refreshEnd)
        if (wait > 0L) ui.postDelayed(refreshEnd, wait) else endRefresh()
    }

    private fun endRefresh() {
        ui.removeCallbacks(refreshEnd)
        if (!refreshing) return
        refreshing = false
        ptrSpin?.cancel()
        ptrSpin = null
        pullSpr.to(0f)
    }

    /** Page and round button follow the pull spring. */
    private fun applyPull(v: Float) {
        web.translationY = max(0f, v)
        val trig = dp(64).toFloat()
        val p = (v / trig).coerceIn(0f, 1f)
        ptr.alpha = (v / (trig * 0.6f)).coerceIn(0f, 1f)
        val sc = 0.55f + 0.45f * p
        ptr.scaleX = sc
        ptr.scaleY = sc
        ptr.translationY = dp(40) + v * 0.5f
        if (pullActive) ptr.rotation = p * 270f
    }

    private fun fillSheet(animateIn: Boolean) {
        sheetTitle.text = t("title") + "  ·  " + hits.size
        sheetAct.text = t("clearlist")
        sheetAct.visibility = View.VISIBLE
        list.removeAllViews()
        var i = 0
        for (h in hits) {
            probe(h)
            val v = row(h)
            val lp = LinearLayout.LayoutParams(-1, -2)
            lp.bottomMargin = dp(8)
            list.addView(v, lp)
            if (animateIn && i < 8) {
                v.alpha = 0f
                v.translationY = dp(16).toFloat()
                v.animate().alpha(1f).translationY(0f).setStartDelay(70L + i * 30L)
                    .setDuration(300).setInterpolator(DecelerateInterpolator()).start()
            }
            i++
        }
    }

    private fun fileOf(h: Hit): String {
        val seg = try { Uri.parse(h.url).lastPathSegment ?: "" } catch (_: Throwable) { "" }
        return if (EXT_RE.containsMatchIn(seg)) seg else ""
    }

    private fun hostOf(u: String): String = try { Uri.parse(u).host ?: u } catch (_: Throwable) { u }

    private fun nameOf(h: Hit): String =
        h.title.ifBlank { fileOf(h).ifBlank { hostOf(h.url) } }.take(90)

    private fun kindLabel(k: String): String = when (k) {
        "m3u8m" -> "HLS"
        "m3u8" -> "HLS"
        "video" -> "VIDEO"
        "file" -> "FILE"
        else -> k.uppercase()
    }

    /** A small rounded tag, for the format and the quality. */
    private fun chip(txt: String, strong: Boolean): TextView {
        val tv = TextView(ctx)
        tv.text = txt
        tv.textSize = 10.5f
        tv.typeface = Typeface.DEFAULT_BOLD
        tv.setTextColor(if (strong) accent else subCol())
        tv.setPadding(dp(7), dp(2), dp(7), dp(2))
        val g = GradientDrawable()
        g.cornerRadius = dp(7).toFloat()
        g.setColor(if (strong) withAlpha(accent, 0.16f) else if (light) 0x0D000000 else 0x14FFFFFF)
        g.setStroke(dp(1), if (strong) withAlpha(accent, 0.38f) else lineCol())
        tv.background = g
        return tv
    }

    private fun row(h: Hit): View {
        val r = LinearLayout(ctx)
        r.orientation = LinearLayout.HORIZONTAL
        r.gravity = Gravity.CENTER_VERTICAL
        r.setPadding(dp(10), dp(10), dp(6), dp(10))
        r.background = glass(18)
        pressable(r) { play(h) }

        val pb = Ico(ctx, I_PLAY, "Play")
        pb.tint(accent)
        pb.glowColor(glowCol())
        pb.background = glass(-1, tint = accent)
        pb.setOnClickListener { play(h) }
        val pbLp = LinearLayout.LayoutParams(dp(44), dp(44))
        pbLp.rightMargin = dp(12)
        r.addView(pb, pbLp)

        val colv = LinearLayout(ctx)
        colv.orientation = LinearLayout.VERTICAL
        val t1 = TextView(ctx)
        t1.text = nameOf(h)
        t1.textSize = 14.5f
        t1.setTextColor(textCol())
        t1.maxLines = 1
        t1.ellipsize = TextUtils.TruncateAt.END
        colv.addView(t1)

        val meta = LinearLayout(ctx)
        meta.orientation = LinearLayout.HORIZONTAL
        meta.gravity = Gravity.CENTER_VERTICAL
        meta.addView(chip(kindLabel(h.kind), false))
        val hs = heights(h)
        for ((i, q) in hs.withIndex()) {
            if (i >= 2) break
            val lp = LinearLayout.LayoutParams(-2, -2)
            lp.leftMargin = dp(5)
            meta.addView(chip(qLabel(q), i == 0), lp)
        }
        if (hs.size > 2) {
            val lp = LinearLayout.LayoutParams(-2, -2)
            lp.leftMargin = dp(5)
            meta.addView(chip("+" + (hs.size - 2), false), lp)
        }
        val t2 = TextView(ctx)
        t2.text = hostOf(h.url)
        t2.textSize = 12f
        t2.setTextColor(subCol())
        t2.maxLines = 1
        t2.ellipsize = TextUtils.TruncateAt.END
        val t2Lp = LinearLayout.LayoutParams(0, -2, 1f)
        t2Lp.leftMargin = dp(8)
        meta.addView(t2, t2Lp)
        val metaLp = LinearLayout.LayoutParams(-1, -2)
        metaLp.topMargin = dp(5)
        colv.addView(meta, metaLp)
        r.addView(colv, LinearLayout.LayoutParams(0, -2, 1f))

        val dl = Ico(ctx, I_DOWNLOAD, t("dl"))
        dl.tint(textCol())
        dl.glowColor(glowCol())
        dl.setOnClickListener { showDownload(h) }
        r.addView(dl, LinearLayout.LayoutParams(dp(44), dp(44)))
        return r
    }

    private fun play(h: Hit) {
        hideSheet()
        val ref = h.ref.ifBlank { pageUrl }
        val ua = curUa
        val nm = autoTitle.ifBlank { nameOf(h) }
        // Ruposh 2026-12-17: direct m3u8 found = play the master playlist NOW, no quality-pick fetch wait
        // (JavGG/JavSeen/JavHD sat in qualities pick for seconds); variants settle inside the player
        if (h.kind == "m3u8m" || h.url.contains(".m3u8", true)) PlayTrace.add("play master at once (no quality wait): " + hostOf(h.url).take(30))
        onPlay(h.url, ref, ua, nm)
    }

    private fun copyLink(u: String) {
        try {
            val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("url", u))
            Toast.makeText(ctx, t("copied"), Toast.LENGTH_SHORT).show()
        } catch (_: Throwable) {
        }
    }

    // ------------------------------------------------------------ menu


    /** Batch translate via the Worker /translate-page route (one
     *  POST per chunk, exact order preserved, KV-cached server
     *  side). If the Worker route is not live yet / fails, fall
     *  back to the direct per-string endpoints so the page still
     *  translates; "" on total failure so JS retries later instead
     *  of caching the original as if translated. */
    private fun translateBatch(list: List<String>): List<String> {
        val missing = list.filter { !trCache.containsKey(it) }.distinct()
        if (missing.isNotEmpty()) {
            try { translateViaWorker(missing) } catch (_: Throwable) {}
            val still = missing.filter { !trCache.containsKey(it) }
            if (still.isNotEmpty()) {
                val latch = java.util.concurrent.CountDownLatch(still.size)
                for (t in still) {
                    Thread {
                        try {
                            val v = translateOne(t)?.trim() ?: ""
                            if (v.isNotEmpty()) trCache[t] = v
                        } catch (_: Throwable) {
                        } finally { latch.countDown() }
                    }.start()
                }
                try { latch.await(25, java.util.concurrent.TimeUnit.SECONDS) } catch (_: Throwable) {}
            }
        }
        return list.map { trCache[it] ?: "" }
    }

    private fun translateViaWorker(missing: List<String>) {
        var i = 0
        while (i < missing.size) {
            val chunk = ArrayList<String>()
            var chars = 0
            while (i < missing.size && chunk.size < 30 && (chars + missing[i].length <= 6000 || chunk.isEmpty())) {
                chunk.add(missing[i]); chars += missing[i].length; i++
            }
            var conn: HttpURLConnection? = null
            try {
                conn = URL("https://onair-ai.tausif01729.workers.dev/translate-page")
                    .openConnection() as HttpURLConnection
                conn.requestMethod = "POST"
                conn.connectTimeout = 8000
                conn.readTimeout = 30000
                conn.doOutput = true
                conn.setRequestProperty("Content-Type", "application/json")
                val body = JSONObject().put("texts", JSONArray(chunk)).toString()
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                if (conn.responseCode !in 200..299) continue
                val resp = JSONObject(conn.inputStream.bufferedReader(Charsets.UTF_8).readText())
                val arr = resp.optJSONArray("texts") ?: continue
                if (arr.length() != chunk.size) continue // count guard: never shift text
                for (k in chunk.indices) {
                    val v = arr.optString(k).trim()
                    if (v.isNotEmpty()) trCache[chunk[k]] = v
                }
            } catch (_: Throwable) {
            } finally {
                try { conn?.disconnect() } catch (_: Throwable) {}
            }
        }
    }

    private fun translateOne(text: String): String? {
        val q = URLEncoder.encode(text, "UTF-8")
        // Many independent endpoints: if one is blocked/slow on the
        // user's network/VPN, the next still answers. One pass only,
        // short timeouts, so a dead endpoint cannot stall the page.
        val urls = listOf(
            "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=en&dt=t&q=" + q,
            "https://translate.google.com/translate_a/single?client=gtx&sl=auto&tl=en&dt=t&q=" + q,
            "https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=auto&tl=en&q=" + q,
            "https://api.mymemory.translated.net/get?q=" + q + "&langpair=autodetect|en"
        )
        for ((idx, u) in urls.withIndex()) {
            var conn: HttpURLConnection? = null
            try {
                conn = URL(u).openConnection() as HttpURLConnection
                conn.connectTimeout = 5000
                conn.readTimeout = 5000
                conn.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/124.0 Mobile Safari/537.36")
                conn.setRequestProperty("Accept", "application/json")
                if (conn.responseCode !in 200..299) continue
                val body = conn.inputStream.bufferedReader(Charsets.UTF_8).readText()
                if (idx == 3) {
                    val v = JSONObject(body).optJSONObject("responseData")?.optString("translatedText") ?: ""
                    if (v.isNotEmpty() && !v.contains("INVALID", true)) return v
                    continue
                }
                val root = JSONArray(body)
                if (idx == 2) {
                    val first = root.optJSONArray(0)
                    val v = if (first != null) first.optString(0) else root.optString(0)
                    if (v.isNotEmpty()) return v
                } else {
                    val segs = root.optJSONArray(0) ?: continue
                    val sb = StringBuilder()
                    for (k in 0 until segs.length()) {
                        val seg = segs.optJSONArray(k) ?: continue
                        sb.append(seg.optString(0))
                    }
                    val v = sb.toString()
                    if (v.isNotEmpty()) return v
                }
            } catch (_: Throwable) {
            } finally {
                try { conn?.disconnect() } catch (_: Throwable) {}
            }
        }
        return null
    }

    /** Whole-page translate is IN-PAGE only (Ruposh 2027-01-01 phone
     *  FAIL: the *.translate.goog proxy answered "Can't translate
     *  this page" on merosoku.com). Never navigate to the proxy.
     *  isTrProxy/trOriginalUrl remain only to rescue a page that is
     *  already sitting on the proxy from the old build. */
    private fun isTrProxy(u: String): Boolean = hostOf(u).lowercase().endsWith(".translate.goog")
    private fun trOriginalUrl(u: String): String? {
        return try {
            if (!isTrProxy(u)) return null
            val uri = android.net.Uri.parse(u)
            val enc = (uri.host ?: return null).lowercase().removeSuffix(".translate.goog")
            val host = enc.replace("--", "\u0001").replace("-", ".").replace("\u0001", "-")
            val params = uri.queryParameterNames.filter { !it.startsWith("_x_tr_") }
                .joinToString("&") { it + "=" + android.net.Uri.encode(uri.getQueryParameter(it) ?: "") }
            "https://$host" + (uri.encodedPath ?: "/") + if (params.isEmpty()) "" else "?$params"
        } catch (_: Throwable) { null }
    }
    private fun rescueFromProxy(view: WebView, u: String) {
        val orig = trOriginalUrl(u) ?: return
        val now = System.currentTimeMillis()
        if (orig == trRescueUrl && now - trRescueAt < 8000) return // no loop
        trRescueUrl = orig; trRescueAt = now
        view.post { try { view.loadUrl(orig) } catch (_: Throwable) {} }
    }

    private fun toggleTranslate() {
        translateOn = !translateOn
        prefs.edit().putBoolean("translateEn", translateOn).apply()
        hideSheet()
        try {
            if (translateOn) {
                Toast.makeText(ctx, t("translating"), Toast.LENGTH_SHORT).show()
                // On the old proxy page: go back to the real page first;
                // onPageFinished then injects the in-page translator.
                if (isTrProxy(pageUrl)) rescueFromProxy(web, pageUrl)
                else if (!autoPlay && !isStart(pageUrl)) web.evaluateJavascript(TRANSLATE_JS, null)
            } else {
                if (isTrProxy(pageUrl)) rescueFromProxy(web, pageUrl)
                else web.evaluateJavascript(TRANSLATE_OFF_JS, null)
            }
        } catch (_: Throwable) {
        }
    }

    private fun fillMenu() {
        sheetTitle.text = t("menu")
        sheetAct.visibility = View.GONE
        list.removeAllViews()
        if (tabs.size > 1) menuRow(t("tabs") + "  \u00B7  " + tabs.size, false, I_TABS) { showSheet(SM_TABS) }
        menuRow(t("uc_new"), false, I_UNDER) { newTab(true) }
        if (!undercover && pageUrl.startsWith("http", true) && !isStart(pageUrl)) {
            menuRow(t("bmthis"), isBookmarked(pageUrl), I_STAR) {
                toggleBookmark()
                fillMenu()
            }
        }
        menuRow(t("bms"), false, I_STAR) { showSheet(SM_BOOKMARKS) }
        if (!undercover) menuRow(t("hist"), false, I_HIST) { showSheet(SM_HISTORY) }
        menuRow(t("dls"), false, I_DOWNLOAD) { showSheet(SM_DOWNLOADS) }
        menuRow(t("find"), false, I_FIND) { showFind() }
        if (pageUrl.startsWith("http", true) && !isStart(pageUrl)) menuRow(t("share"), false, I_SHARE) { shareLink() }
        menuRow(t("ads"), adsOn, I_SHIELD) { toggleAds() }
        if (darkSupported()) menuRow(t("dark"), darkOn, I_MOON) { toggleDark() }
        menuRow(t("desktop"), desktop, I_DESKTOP) { toggleDesktop() }
        menuRow(t("translate"), translateOn, I_TRANSLATE) { toggleTranslate() }
        menuRow(t("copypage"), false, I_LINK) {
            hideSheet()
            if (!isStart(pageUrl)) copyLink(pageUrl)
        }
        menuRow(t("cleardata"), false, I_TRASH) { clearData() }
    }

    private fun menuRow(label: String, on: Boolean, icon: Int, act: () -> Unit) {
        val r = LinearLayout(ctx)
        r.orientation = LinearLayout.HORIZONTAL
        r.gravity = Gravity.CENTER_VERTICAL
        r.setPadding(dp(10), dp(8), dp(14), dp(8))
        r.background = glass(18)
        pressable(r) { act() }
        val ic = Ico(ctx, icon)
        ic.touchFx = false
        ic.isClickable = false
        ic.tint(if (on) accent else textCol())
        ic.background = glass(-1, tint = if (on) accent else 0)
        val icLp = LinearLayout.LayoutParams(dp(40), dp(40))
        icLp.rightMargin = dp(12)
        r.addView(ic, icLp)
        val tv = TextView(ctx)
        tv.text = label
        tv.textSize = 15f
        tv.setTextColor(textCol())
        r.addView(tv, LinearLayout.LayoutParams(0, -2, 1f))
        if (on) {
            val ck = Ico(ctx, I_CHECK)
            ck.touchFx = false
            ck.isClickable = false
            ck.tint(accent)
            r.addView(ck, LinearLayout.LayoutParams(dp(28), dp(28)))
        }
        val lp = LinearLayout.LayoutParams(-1, -2)
        lp.bottomMargin = dp(8)
        list.addView(r, lp)
    }

    private fun toggleDesktop() {
        desktop = !desktop
        curUa = if (desktop) DESKTOP_UA else ua
        web.settings.userAgentString = curUa
        hideSheet()
        web.reload()
    }

    private fun clearData() {
        try {
            CookieManager.getInstance().removeAllCookies(null)
            CookieManager.getInstance().flush()
            WebStorage.getInstance().deleteAllData()
            web.clearCache(true)
            web.clearHistory()
            prefs.edit().remove("hist").apply()
        } catch (_: Throwable) {
        }
        clearHits()
        Toast.makeText(ctx, t("cleared"), Toast.LENGTH_SHORT).show()
        loadStart()
    }

    // ------------------------------------------------------------ bookmarks, history, start page buttons

    private fun loadList(key: String): ArrayList<Entry> {
        val out = ArrayList<Entry>()
        try {
            val a = JSONArray(prefs.getString(key, "[]"))
            for (i in 0 until a.length()) {
                val o = a.getJSONObject(i)
                out.add(Entry(o.optString("u"), o.optString("t")))
            }
        } catch (_: Throwable) {
        }
        return out
    }

    private fun saveList(key: String, l: List<Entry>) {
        try {
            val a = JSONArray()
            for (e in l) a.put(JSONObject().put("u", e.url).put("t", e.title))
            prefs.edit().putString(key, a.toString()).apply()
        } catch (_: Throwable) {
        }
    }

    private fun addHistory(url: String, title: String?) {
        if (undercover || !url.startsWith("http", true) || isStart(url)) return
        val l = loadList("hist")
        l.removeAll { it.url == url }
        l.add(0, Entry(url, (title ?: "").trim()))
        while (l.size > 100) l.removeAt(l.size - 1)
        saveList("hist", l)
    }

    private fun isBookmarked(url: String): Boolean = loadList("bm").any { it.url == url }

    private fun toggleBookmark() {
        val l = loadList("bm")
        if (l.any { it.url == pageUrl }) l.removeAll { it.url == pageUrl }
        else l.add(0, Entry(pageUrl, (web.title ?: "").trim()))
        saveList("bm", l)
    }

    /** Bookmarks or history, shown in the same bottom sheet. */
    private fun fillSaved(mode: Int) {
        val key = if (mode == SM_BOOKMARKS) "bm" else "hist"
        val items = loadList(key)
        sheetTitle.text = t(if (mode == SM_BOOKMARKS) "bms" else "hist")
        sheetAct.text = t("clearlist")
        sheetAct.visibility = if (items.isEmpty()) View.GONE else View.VISIBLE
        list.removeAllViews()
        if (items.isEmpty()) {
            val tv = TextView(ctx)
            tv.text = t(if (mode == SM_BOOKMARKS) "nobm" else "nohist")
            tv.textSize = 14f
            tv.setTextColor(subCol())
            tv.setPadding(dp(4), dp(8), dp(4), dp(12))
            list.addView(tv, LinearLayout.LayoutParams(-1, -2))
            return
        }
        for (e in items) {
            val lp = LinearLayout.LayoutParams(-1, -2)
            lp.bottomMargin = dp(8)
            list.addView(savedRow(e, key, mode), lp)
        }
    }


    // ------------------------------------------------------------ downloads page (menu > Downloads)

    private class DlRowViews(val pb: android.widget.ProgressBar, val st: TextView, val info: TextView)

    private var dlLis: (() -> Unit)? = null
    private var dlSigStr = ""
    private val dlViews = HashMap<Long, DlRowViews>()

    private fun dlSigNow(): String =
        Downloads.list().joinToString(",") { it.id.toString() + it.state.name + (if (it.progress() < 0f) "u" else "k") }

    private fun dlIsLive(i: DlItem): Boolean =
        i.state == DlState.RUNNING || i.state == DlState.SAVING || i.state == DlState.QUEUED || i.state == DlState.WAITING_WIFI

    private fun dlStateText(i: DlItem): String {
        val base = when (i.state) {
            DlState.QUEUED -> t("dl_s_queued")
            DlState.RUNNING -> t("dl_s_run")
            DlState.SAVING -> t("dl_s_save")
            DlState.WAITING_WIFI -> t("dl_s_wifi")
            DlState.PAUSED -> t("dl_s_pause")
            DlState.DONE -> t("dl_s_done")
            DlState.FAILED -> t("dl_s_fail")
        }
        val p = i.progress()
        return if (p >= 0f && i.state != DlState.DONE && i.state != DlState.FAILED) base + "  \u00B7  " + (p * 100).toInt() + "%" else base
    }

    private fun dlInfoText(i: DlItem): String {
        if (i.state == DlState.DONE) {
            val d = if (i.finishedAt > 0) "  \u00B7  " + java.text.DateFormat.getDateInstance().format(java.util.Date(i.finishedAt)) else ""
            return Downloads.size(i.total) + d
        }
        if (i.state == DlState.FAILED) return i.error
        val parts = ArrayList<String>()
        parts.add(if (i.total > 0) Downloads.size(i.done) + " / " + Downloads.size(i.total) else Downloads.size(i.done))
        if (i.state == DlState.RUNNING && i.speed > 0) {
            parts.add(Downloads.size(i.speed) + "/s")
            if (i.total > 0) {
                val s = ((i.total - i.done).coerceAtLeast(0L) / i.speed).toInt()
                parts.add(if (s >= 3600) (s / 3600).toString() + "h " + (s % 3600 / 60) + "m" else if (s >= 60) (s / 60).toString() + "m " + (s % 60) + "s" else s.toString() + "s")
            }
        }
        return parts.joinToString("  \u00B7  ")
    }

    private fun dlSetProgress(pb: android.widget.ProgressBar, i: DlItem) {
        val p = i.progress()
        if (p < 0f && dlIsLive(i)) {
            if (!pb.isIndeterminate) pb.isIndeterminate = true
        } else {
            if (pb.isIndeterminate) pb.isIndeterminate = false
            pb.progress = (if (p < 0f) 0f else p * 1000f).toInt()
        }
    }

    private fun dlButton(label: String, onTap: (TextView) -> Unit): TextView {
        val b = TextView(ctx)
        b.text = label
        b.textSize = 13f
        b.typeface = Typeface.DEFAULT_BOLD
        b.setTextColor(textCol())
        b.gravity = Gravity.CENTER
        b.setPadding(dp(14), 0, dp(14), 0)
        b.background = glass(-1)
        pressable(b) { onTap(b) }
        return b
    }

    /** Dangerous buttons (Delete, Cancel) need a second tap within 3 seconds. */
    private fun dlConfirmButton(label: String, act: () -> Unit): TextView =
        dlButton(label) { b ->
            if (b.tag == "arm") {
                b.tag = null
                act()
            } else {
                b.tag = "arm"
                b.text = t("dl_sure")
                ui.postDelayed({ if (b.tag == "arm") { b.tag = null; b.text = label } }, 3000)
            }
        }

    private fun dlOpen(i: DlItem) {
        if (!Downloads.outputExists(i)) {
            Toast.makeText(ctx, t("dl_missing"), Toast.LENGTH_SHORT).show()
            return
        }
        val o = i.outUri
        val u = if (o.startsWith("content://")) Uri.parse(o) else Uri.fromFile(java.io.File(o))
        val e = i.ext.lowercase()
        val media = e in setOf("mp4", "m4v", "mkv", "webm", "ts", "mov", "flv", "3gp", "mp3", "m4a", "aac", "ogg")
        if (media) {
            hideSheet()
            onPlay(u.toString(), "", "", i.name)
            return
        }
        try {
            val mt = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(e) ?: "*/*"
            val it = Intent(Intent.ACTION_VIEW).setDataAndType(u, mt)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            ctx.startActivity(it)
        } catch (_: Throwable) {
            Toast.makeText(ctx, t("dl_noapp"), Toast.LENGTH_SHORT).show()
        }
    }

    private fun dlShare(i: DlItem) {
        if (!Downloads.outputExists(i)) {
            Toast.makeText(ctx, t("dl_missing"), Toast.LENGTH_SHORT).show()
            return
        }
        try {
            val o = i.outUri
            val u = if (o.startsWith("content://")) Uri.parse(o) else Uri.fromFile(java.io.File(o))
            val send = Intent(Intent.ACTION_SEND).apply {
                type = "*/*"
                putExtra(Intent.EXTRA_STREAM, u)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val ch = Intent.createChooser(send, i.name).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            ctx.startActivity(ch)
        } catch (_: Throwable) {
            Toast.makeText(ctx, t("dl_noapp"), Toast.LENGTH_SHORT).show()
        }
    }

    private fun dlRowView(i: DlItem): View {
        val r = LinearLayout(ctx)
        r.orientation = LinearLayout.VERTICAL
        r.setPadding(dp(14), dp(12), dp(14), dp(12))
        r.background = glass(18)

        val head = LinearLayout(ctx)
        head.orientation = LinearLayout.HORIZONTAL
        head.gravity = Gravity.CENTER_VERTICAL
        val nm = TextView(ctx)
        nm.text = i.name
        nm.textSize = 15f
        nm.typeface = Typeface.DEFAULT_BOLD
        nm.setTextColor(textCol())
        nm.maxLines = 1
        nm.ellipsize = TextUtils.TruncateAt.END
        head.addView(nm, LinearLayout.LayoutParams(0, -2, 1f))
        if (i.incog) {
            val ucLp = LinearLayout.LayoutParams(-2, -2)
            ucLp.leftMargin = dp(8)
            head.addView(chip(t("uc"), true), ucLp)
        }
        val exLp = LinearLayout.LayoutParams(-2, -2)
        exLp.leftMargin = dp(8)
        head.addView(chip(i.ext.uppercase(), false), exLp)
        r.addView(head, LinearLayout.LayoutParams(-1, -2))

        val pb = android.widget.ProgressBar(ctx, null, android.R.attr.progressBarStyleHorizontal)
        pb.max = 1000
        pb.progressTintList = android.content.res.ColorStateList.valueOf(accent)
        pb.indeterminateTintList = android.content.res.ColorStateList.valueOf(accent)
        pb.progressBackgroundTintList = android.content.res.ColorStateList.valueOf(lineCol())
        dlSetProgress(pb, i)
        if (i.state == DlState.DONE) pb.visibility = View.GONE
        val pbLp = LinearLayout.LayoutParams(-1, dp(6))
        pbLp.topMargin = dp(10)
        r.addView(pb, pbLp)

        val st = TextView(ctx)
        st.text = dlStateText(i)
        st.textSize = 13f
        st.setTextColor(if (i.state == DlState.FAILED) 0xFFFF9F6B.toInt() else if (i.state == DlState.DONE) 0xFF7CCB8B.toInt() else accent)
        val stLp = LinearLayout.LayoutParams(-1, -2)
        stLp.topMargin = dp(8)
        r.addView(st, stLp)
        val info = TextView(ctx)
        info.text = dlInfoText(i)
        info.textSize = 12f
        info.setTextColor(subCol())
        val inLp = LinearLayout.LayoutParams(-1, -2)
        inLp.topMargin = dp(2)
        r.addView(info, inLp)

        val btns = LinearLayout(ctx)
        btns.orientation = LinearLayout.HORIZONTAL
        val id = i.id
        val list2 = ArrayList<TextView>()
        when {
            i.state == DlState.DONE -> {
                val media = i.ext.lowercase() in setOf("mp4", "m4v", "mkv", "webm", "ts", "mov", "flv", "3gp", "mp3", "m4a", "aac", "ogg")
                list2.add(dlButton(t(if (media) "dl_play" else "dl_open")) { dlOpen(i) })
                list2.add(dlButton(t("dl_share")) { dlShare(i) })
                list2.add(dlConfirmButton(t("dl_delete")) { Downloads.remove(id, true) })
            }
            i.state == DlState.FAILED -> {
                list2.add(dlButton(t("dl_retry")) { Downloads.start(id) })
                list2.add(dlButton(t("dl_remove")) { Downloads.remove(id, false) })
            }
            i.state == DlState.PAUSED -> {
                list2.add(dlButton(t("dl_resume")) { Downloads.start(id) })
                list2.add(dlConfirmButton(t("dl_cancel")) { Downloads.remove(id, false) })
            }
            else -> {
                list2.add(dlButton(t("dl_pause")) { Downloads.pause(id) })
                list2.add(dlConfirmButton(t("dl_cancel")) { Downloads.remove(id, false) })
            }
        }
        for (b in list2) {
            val lp = LinearLayout.LayoutParams(-2, dp(38))
            lp.rightMargin = dp(8)
            btns.addView(b, lp)
        }
        val bLp = LinearLayout.LayoutParams(-1, -2)
        bLp.topMargin = dp(10)
        r.addView(btns, bLp)

        dlViews[i.id] = DlRowViews(pb, st, info)
        return r
    }

    private fun fillDownloads() {
        sheetTitle.text = t("dls")
        val all = Downloads.list()
        sheetAct.text = t("dl_clearfin")
        sheetAct.visibility = if (all.any { it.state == DlState.DONE || it.state == DlState.FAILED }) View.VISIBLE else View.GONE
        list.removeAllViews()
        dlViews.clear()
        dlSigStr = dlSigNow()
        if (all.isEmpty()) {
            val tv = TextView(ctx)
            tv.text = t("dl_none")
            tv.textSize = 14f
            tv.setTextColor(subCol())
            tv.setPadding(dp(4), dp(8), dp(4), dp(12))
            list.addView(tv, LinearLayout.LayoutParams(-1, -2))
        } else {
            val bar = LinearLayout(ctx)
            bar.orientation = LinearLayout.HORIZONTAL
            if (all.any { dlIsLive(it) }) {
                val lp = LinearLayout.LayoutParams(-2, dp(38))
                lp.rightMargin = dp(8)
                bar.addView(dlButton(t("dl_pauseall")) { Downloads.pauseAll() }, lp)
            }
            if (all.any { it.state == DlState.PAUSED || it.state == DlState.FAILED }) {
                val lp = LinearLayout.LayoutParams(-2, dp(38))
                lp.rightMargin = dp(8)
                bar.addView(dlButton(t("dl_resumeall")) { Downloads.startAll() }, lp)
            }
            if (bar.childCount > 0) {
                val lp = LinearLayout.LayoutParams(-1, -2)
                lp.bottomMargin = dp(10)
                list.addView(bar, lp)
            }
            val ordered = all.filter { dlIsLive(it) || it.state == DlState.PAUSED } +
                all.filter { it.state == DlState.FAILED } + all.filter { it.state == DlState.DONE }
            for (i in ordered) {
                val lp = LinearLayout.LayoutParams(-1, -2)
                lp.bottomMargin = dp(8)
                list.addView(dlRowView(i), lp)
            }
        }
        if (dlLis == null) {
            val l: () -> Unit = { dlTick() }
            dlLis = l
            Downloads.addListener(l)
        }
    }

    /** Called by the download engine every half second: updates the open page without rebuilding it. */
    private fun dlTick() {
        if (sheet.visibility != View.VISIBLE || sheetMode != SM_DOWNLOADS) {
            dlLis?.let { Downloads.removeListener(it) }
            dlLis = null
            return
        }
        if (dlSigNow() != dlSigStr) {
            fillDownloads()
            return
        }
        for (i in Downloads.list()) {
            val v = dlViews[i.id] ?: continue
            dlSetProgress(v.pb, i)
            v.st.text = dlStateText(i)
            v.info.text = dlInfoText(i)
        }
    }

    private val favCache = java.util.concurrent.ConcurrentHashMap<String, Bitmap>()
    private val favIo = Executors.newFixedThreadPool(3)

    /** Round website logo (fills the whole circle). Shows the first letter until the logo is loaded. */
    private fun favView(url: String): View {
        val host = hostOf(url)
        val box = FrameLayout(ctx)
        val bg = GradientDrawable()
        bg.shape = GradientDrawable.OVAL
        bg.setColor(if (light) 0x14000000 else 0x1AFFFFFF)
        box.background = bg
        box.clipToOutline = true
        box.outlineProvider = object : ViewOutlineProvider() {
            override fun getOutline(v: View, o: Outline) { o.setOval(0, 0, v.width, v.height) }
        }
        val tv = TextView(ctx)
        tv.text = host.removePrefix("www.").take(1).uppercase()
        tv.textSize = 16f
        tv.gravity = Gravity.CENTER
        tv.setTextColor(subCol())
        box.addView(tv, FrameLayout.LayoutParams(-1, -1))
        val iv = ImageView(ctx)
        iv.scaleType = ImageView.ScaleType.CENTER_CROP
        box.addView(iv, FrameLayout.LayoutParams(-1, -1))
        if (host.isEmpty()) return box
        val cached = favCache[host]
        if (cached != null) {
            iv.setImageBitmap(cached)
            return box
        }
        favIo.execute {
            try {
                val c = URL("https://www.google.com/s2/favicons?domain=" + host + "&sz=128").openConnection() as HttpURLConnection
                c.connectTimeout = 6000
                c.readTimeout = 6000
                val bmp = c.inputStream.use { BitmapFactory.decodeStream(it) }
                if (bmp != null) {
                    favCache[host] = bmp
                    ui.post { iv.setImageBitmap(bmp) }
                }
            } catch (_: Throwable) {
            }
        }
        return box
    }

    private fun savedRow(e: Entry, key: String, mode: Int): View {
        val r = LinearLayout(ctx)
        r.orientation = LinearLayout.HORIZONTAL
        r.gravity = Gravity.CENTER_VERTICAL
        r.setPadding(dp(12), dp(10), dp(6), dp(10))
        r.background = glass(18)
        pressable(r) {
            hideSheet()
            web.loadUrl(e.url)
        }
        val fv = favView(e.url)
        val fvLp = LinearLayout.LayoutParams(dp(40), dp(40))
        fvLp.rightMargin = dp(12)
        r.addView(fv, fvLp)
        val colv = LinearLayout(ctx)
        colv.orientation = LinearLayout.VERTICAL
        val t1 = TextView(ctx)
        t1.text = e.title.ifBlank { hostOf(e.url) }
        t1.textSize = 14.5f
        t1.setTextColor(textCol())
        t1.maxLines = 1
        t1.ellipsize = TextUtils.TruncateAt.END
        colv.addView(t1)
        val t2 = TextView(ctx)
        t2.text = hostOf(e.url)
        t2.textSize = 12f
        t2.setTextColor(subCol())
        t2.maxLines = 1
        t2.ellipsize = TextUtils.TruncateAt.END
        val t2Lp = LinearLayout.LayoutParams(-1, -2)
        t2Lp.topMargin = dp(3)
        colv.addView(t2, t2Lp)
        r.addView(colv, LinearLayout.LayoutParams(0, -2, 1f))
        val x = Ico(ctx, I_CLOSE, "Remove")
        x.tint(subCol())
        x.glowColor(glowCol())
        x.setOnClickListener {
            val l = loadList(key)
            l.removeAll { it.url == e.url }
            saveList(key, l)
            fillSaved(mode)
        }
        r.addView(x, LinearLayout.LayoutParams(dp(44), dp(44)))
        return r
    }

    /** The "Clear" button of the bottom sheet: clears whatever list is open. */
    private fun sheetAction() {
        when (sheetMode) {
            SM_BOOKMARKS -> {
                prefs.edit().remove("bm").apply()
                fillSaved(SM_BOOKMARKS)
            }
            SM_HISTORY -> {
                prefs.edit().remove("hist").apply()
                fillSaved(SM_HISTORY)
            }
            SM_TABS -> newTab()
            SM_DOWNLOADS -> {
                Downloads.clearFinished()
                fillDownloads()
            }
            else -> clearHits()
        }
    }

    // ------------------------------------------------------------ tabs

    /** Remembers the open page (address, title, history, found videos) so the tab can be opened again later. */
    private fun saveTab() {
        val t = tabs.getOrNull(cur) ?: return
        val b = Bundle()
        try { web.saveState(b) } catch (_: Throwable) {}
        t.state = b
        t.url = pageUrl
        t.title = (web.title ?: "").trim()
        t.hits.clear()
        t.hits.addAll(hits)
        t.thumb = if (pageUrl.isEmpty() || isStart(pageUrl)) null else snapThumb()
    }

    /** Shows tab i in the page view (the tab that was open before must already be saved). */
    private fun openTab(i: Int) {
        val t = tabs[i]
        cur = i
        syncIncog()
        if (findBar.visibility == View.VISIBLE) hideFind()
        hits.clear()
        hits.addAll(t.hits)
        refreshPill()
        pageUrl = t.url   // same address, so the found videos are not wiped when the page starts
        guardUrl = if (t.url.isEmpty() || isStart(t.url)) null else t.url
        val st = t.state
        var ok = false
        if (st != null) ok = try { web.restoreState(st) != null } catch (_: Throwable) { false }
        if (!ok) {
            if (t.url.isEmpty() || isStart(t.url)) {
                wipeHistory = true
                loadStart()
            } else web.loadUrl(t.url)
        }
        refreshNav()
        refreshUrlUi()
    }

    private fun switchTab(i: Int) {
        hideSheet()
        if (i == cur || i !in tabs.indices) return
        saveTab()
        leavePage()
        openTab(i)
    }

    private fun newTab(incog: Boolean = false) {
        hideSheet()
        saveTab()
        leavePage()
        val ucFirst = incog && tabs.none { it.incog }
        tabs.add(PageTab().also { it.incog = incog })
        if (incog) Downloads.incogOpen = true
        cur = tabs.size - 1
        syncIncog()
        introHome = false
        if (findBar.visibility == View.VISIBLE) hideFind()
        hits.clear()
        refreshPill()
        pageUrl = ""
        armWipe()
        loadStart()
        refreshNav()
        refreshUrlUi()
        refreshTabBadge()
        if (ucFirst) showUcWarning()
    }

    private fun closeTab(i: Int) {
        if (i !in tabs.indices) return
        if (tabs.size == 1) {
            // the last tab is not removed, it just goes back to the home page
            hideSheet()
            leavePage()
            tabs[0] = PageTab()
            syncIncog()
            hits.clear()
            refreshPill()
            pageUrl = ""
            armWipe()
            loadStart()
            ucCheckClosed()
            return
        }
        val wasOpen = i == cur
        tabs.removeAt(i)
        if (wasOpen) openTab(min(i, tabs.size - 1)) else if (i < cur) cur--
        refreshTabBadge()
        fillTabs()
        ucCheckClosed()
    }

    // ------------------------------------------------------------ animated tab switcher

    /** A small picture of the open page (used as the tab preview). */
    private fun snapThumb(): Bitmap? {
        return try {
            val w = web.width
            val h = web.height
            if (w <= 0 || h <= 0) {
                null
            } else {
                val s = 0.3f
                val bmp = Bitmap.createBitmap(max(1, (w * s).toInt()), max(1, (h * s).toInt()), Bitmap.Config.RGB_565)
                val c = Canvas(bmp)
                c.drawColor(bgCol())
                c.scale(s, s)
                web.draw(c)
                bmp
            }
        } catch (_: Throwable) {
            null
        }
    }

    /** With more than one tab, the "+" button shows how many tabs are open and glows softly. */
    private fun refreshTabBadge() {
        val n = tabs.size
        tabBadge.visibility = if (n > 1) View.VISIBLE else View.GONE
        tabBadge.text = if (n > 99) "99+" else n.toString()
        navNew.steady(if (n > 1) 0.7f else 0f)
    }

    private fun ambA(): Int =
        if (isMono()) (if (light) 0xFFFFFFFF.toInt() else 0xFF272727.toInt())
        else withAlpha(accent, if (light) 0.12f else 0.16f)

    private fun ambB(): Int =
        if (isMono()) (if (light) 0xFFE4E1D9.toInt() else 0xFF1B1B1B.toInt())
        else withAlpha(accent, if (light) 0.07f else 0.09f)

    /** The animated tab switcher: the "+" button flies away, the page breaks into boxes, the logo brings the tabs. */
    private fun openSwitcher() {
        if (wheelRoot != null) return
        if (findBar.visibility == View.VISIBLE) hideFind()
        saveTab()
        val w = width
        val h = height
        if (w <= 0 || h <= 0 || tabs.size < 2) {
            showSheet(SM_TABS)
            return
        }
        // picture of the "+" button (with its number)
        var icon: Bitmap? = null
        try {
            if (newCell.width > 0 && newCell.height > 0) {
                icon = Bitmap.createBitmap(newCell.width, newCell.height, Bitmap.Config.ARGB_8888)
                newCell.draw(Canvas(icon))
            }
        } catch (_: Throwable) {
            icon = null
        }
        val pa = IntArray(2)
        val pb = IntArray(2)
        newCell.getLocationInWindow(pa)
        getLocationInWindow(pb)
        val icx = (pa[0] - pb[0]) + newCell.width / 2f
        val icy = (pa[1] - pb[1]) + newCell.height / 2f
        newCell.visibility = View.INVISIBLE
        // picture of the whole browser screen (the "+" slot is already empty)
        val sc = 0.75f
        var shot: Bitmap? = null
        try {
            val sb = Bitmap.createBitmap(max(1, (w * sc).toInt()), max(1, (h * sc).toInt()), Bitmap.Config.RGB_565)
            val c = Canvas(sb)
            c.scale(sc, sc)
            draw(c)
            shot = sb
        } catch (_: Throwable) {
            shot = null
        }

        val real = ArrayList<Int>()   // wheel card number -> real tab number (only the tabs of the open mode)
        val cards = ArrayList<WheelCard>()
        for ((n, tb) in tabs.withIndex()) {
            if (tb.incog != undercover) continue
            real.add(n)
            val home = tb.url.isEmpty() || isStart(tb.url)
            cards.add(
                WheelCard(
                    if (home) "Onair" else tb.title.ifBlank { hostOf(tb.url) },
                    (if (tb.incog) t("uc") + "  \u00B7  " else "") + (if (home) t("start") else hostOf(tb.url).removePrefix("www.")),
                    home,
                    if (home) null else tb.thumb
                )
            )
        }

        // bottom buttons: back + new tab
        val bar2 = LinearLayout(ctx)
        bar2.orientation = LinearLayout.HORIZONTAL
        bar2.gravity = Gravity.CENTER_VERTICAL
        val back = Ico(ctx, I_BACK, "Back")
        back.tint(textCol())
        back.glowColor(glowCol())
        back.background = glass(frost = true)
        back.setOnClickListener { closeSwitcher() }
        bar2.addView(back, LinearLayout.LayoutParams(dp(48), dp(48)))
        val nw = TextView(ctx)
        nw.text = "+  " + t("newtab")
        nw.textSize = 15f
        nw.typeface = Typeface.DEFAULT_BOLD
        nw.setTextColor(textCol())
        nw.gravity = Gravity.CENTER
        nw.setPadding(dp(22), 0, dp(22), 0)
        nw.background = glass(-1, tint = accent, frost = true)
        pressable(nw) { newFromSwitcher() }
        val other = tabs.any { it.incog != undercover }
        val swTv = TextView(ctx)
        swTv.text = if (undercover) t("tabs_normal") else t("uc_tabs")
        swTv.textSize = 13f
        swTv.typeface = Typeface.DEFAULT_BOLD
        swTv.setTextColor(textCol())
        swTv.gravity = Gravity.CENTER
        swTv.setPadding(dp(14), 0, dp(14), 0)
        swTv.background = glass(-1, frost = true)
        pressable(swTv) {
            closeSwitcher()
            val k = tabs.indexOfFirst { it.incog != undercover }
            if (k >= 0) { saveTab(); openTab(k) } else newTab(!undercover)
        }
        val nwLp = LinearLayout.LayoutParams(-2, dp(48))
        nwLp.leftMargin = dp(12)
        bar2.addView(nw, nwLp)
        if (other || !undercover) {
            val swLp = LinearLayout.LayoutParams(-2, dp(48))
            swLp.leftMargin = dp(12)
            bar2.addView(swTv, swLp)
        }
        val del = Ico(ctx, I_TRASH, t("closeall"))
        del.tint(textCol())
        del.glowColor(glowCol())
        del.background = glass(frost = true)
        del.setOnClickListener { closeAllTabs() }
        val delLp = LinearLayout.LayoutParams(dp(48), dp(48))
        delLp.leftMargin = dp(12)
        bar2.addView(del, delLp)
        bar2.alpha = 0f

        val wv = TabWheel(
            ctx = ctx,
            shot = shot,
            shotScale = sc,
            icon = icon,
            iconX = icx,
            iconY = icy,
            light = light,
            accent = accent,
            txt = textCol(),
            sub = subCol(),
            base = bgCol(),
            amb1 = ambA(),
            amb2 = ambB(),
            label = t("tabs"),
            cards = cards,
            startIndex = real.indexOf(cur).coerceAtLeast(0),
            onPick = { i -> pickFromSwitcher(real.getOrElse(i) { cur }) },
            onShut = { i ->
                if (i in real.indices) {
                    val r = real.removeAt(i)
                    for (k in real.indices) if (real[k] > r) real[k]--
                    closeTab(r)
                    refreshTabBadge()
                }
            },
            onLast = { closeTab(real.firstOrNull() ?: 0); closeSwitcher() },
            onIntro = { p ->
                bar2.alpha = p
                bar2.translationY = (1f - p) * dp(24)
            }
        )
        val root = FrameLayout(ctx)
        root.isClickable = true
        root.addView(wv, FrameLayout.LayoutParams(-1, -1))
        val barLp = FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
        barLp.bottomMargin = dp(30)
        root.addView(bar2, barLp)
        addView(root, FrameLayout.LayoutParams(-1, -1))
        wheel = wv
        wheelRoot = root
    }

    /** Fades the switcher away. The page that is open stays as it is. */
    private fun closeSwitcher() {
        val wv = wheel ?: return
        val root = wheelRoot
        wheel = null
        wv.leave {
            try { if (root != null) removeView(root) } catch (_: Throwable) {}
            wheelRoot = null
            wv.free()
            newCell.alpha = 0f
            newCell.visibility = View.VISIBLE
            newCell.animate().alpha(1f).setDuration(180).start()
            refreshTabBadge()
        }
    }

    /** Closes every tab and leaves one fresh home page. */
    private fun closeAllTabs() {
        closeSwitcher()
        hideSheet()
        val mode = undercover
        for (tb in tabs) if (tb.incog == mode) tb.thumb = null
        tabs.removeAll { it.incog == mode }
        if (tabs.isEmpty()) tabs.add(PageTab())
        openTab(0)
        refreshTabBadge()
        ucCheckClosed()
    }

    private fun pickFromSwitcher(i: Int) {
        if (i in tabs.indices) switchTab(i)
        closeSwitcher()
    }

    private fun newFromSwitcher() {
        closeSwitcher()
        newTab()
    }

    private fun fillTabs() {
        sheetTitle.text = t("tabs") + "  \u00B7  " + tabs.size
        sheetAct.text = t("newtab")
        sheetAct.visibility = View.VISIBLE
        list.removeAllViews()
        val normal = tabs.withIndex().filter { !it.value.incog }
        val under = tabs.withIndex().filter { it.value.incog }
        fun section(title: String, l: List<IndexedValue<PageTab>>) {
            if (l.isEmpty()) return
            if (normal.isNotEmpty() && under.isNotEmpty()) {
                val hd = TextView(ctx)
                hd.text = title + "  \u00B7  " + l.size
                hd.textSize = 12.5f
                hd.typeface = Typeface.DEFAULT_BOLD
                hd.setTextColor(subCol())
                hd.setPadding(dp(4), dp(6), dp(4), dp(8))
                list.addView(hd, LinearLayout.LayoutParams(-1, -2))
            }
            for ((i, tb) in l) {
                val lp = LinearLayout.LayoutParams(-1, -2)
                lp.bottomMargin = dp(8)
                list.addView(tabRow(tb, i), lp)
            }
        }
        section(t("tabs"), normal)
        section(t("uc"), under)
        val all = TextView(ctx)
        all.text = t("closeall")
        all.textSize = 14f
        all.typeface = Typeface.DEFAULT_BOLD
        all.setTextColor(textCol())
        all.gravity = Gravity.CENTER
        all.setPadding(dp(16), dp(12), dp(16), dp(12))
        all.background = glass(18)
        pressable(all) { closeAllTabs() }
        list.addView(all, LinearLayout.LayoutParams(-1, -2))
    }

    private fun tabRow(tb: PageTab, i: Int): View {
        val home = tb.url.isEmpty() || isStart(tb.url)
        val r = LinearLayout(ctx)
        r.orientation = LinearLayout.HORIZONTAL
        r.gravity = Gravity.CENTER_VERTICAL
        r.setPadding(dp(16), dp(10), dp(6), dp(10))
        r.background = if (i == cur) glass(18, tint = accent) else glass(18)
        pressable(r) { switchTab(i) }
        val colv = LinearLayout(ctx)
        colv.orientation = LinearLayout.VERTICAL
        val t1 = TextView(ctx)
        t1.text = if (home) "Onair" else tb.title.ifBlank { hostOf(tb.url) }
        t1.textSize = 14.5f
        t1.setTextColor(textCol())
        t1.maxLines = 1
        t1.ellipsize = TextUtils.TruncateAt.END
        colv.addView(t1)
        val t2 = TextView(ctx)
        t2.text = (if (tb.incog) t("uc") + "  \u00B7  " else "") + (if (home) t("start") else hostOf(tb.url))
        t2.textSize = 12f
        t2.setTextColor(subCol())
        t2.maxLines = 1
        t2.ellipsize = TextUtils.TruncateAt.END
        val t2Lp = LinearLayout.LayoutParams(-1, -2)
        t2Lp.topMargin = dp(3)
        colv.addView(t2, t2Lp)
        r.addView(colv, LinearLayout.LayoutParams(0, -2, 1f))
        val x = Ico(ctx, I_CLOSE, "Close")
        x.tint(subCol())
        x.glowColor(glowCol())
        x.setOnClickListener { closeTab(i) }
        r.addView(x, LinearLayout.LayoutParams(dp(44), dp(44)))
        return r
    }

    // ------------------------------------------------------------ own websites on the start page

    private val defaultSites = listOf(
        "https://duckduckgo.com/" to "DuckDuckGo",
        "https://movielinkbd.one/" to "MovieLinkBD",
        "https://www.youtube.com/" to "YouTube",
        "https://archive.org/" to "Internet Archive",
        "https://www.wikipedia.org/" to "Wikipedia"
    )

    private fun siteHtml(url: String, name: String): String {
        val h = hostOf(url).removePrefix("www.")
        if (h == "youtube.com" || h == "m.youtube.com" || h == "youtu.be") {
            return "<a class='q fx' href='" + enc(url) + "'><i class='yt'><svg viewBox='0 0 40 40'><path d='M15 11.5v17l14-8.5z' fill='#fff'/></svg></i><span>" +
                enc(name) + "</span><b class='mn' data-u='" + enc(url) + "'></b></a>\n"
        }
        val letter = enc(name.trim().take(1).uppercase())
        return "<a class='q fx' href='" + enc(url) + "'><i>" + letter +
            "<img src='https://www.google.com/s2/favicons?domain=" + enc(h) +
            "&sz=128' alt='' referrerpolicy='no-referrer' onload='this.parentNode.className+=\" ok\"' onerror='this.remove()'></i><span>" +
            enc(name) + "</span><b class='mn' data-u='" + enc(url) + "'></b></a>\n"
    }

    private fun quickSitesHtml(): String {
        val sb = StringBuilder()
        val hidden = loadList("qh").map { it.url }
        for ((u, n) in defaultSites) if (u !in hidden) sb.append(siteHtml(u, n))
        for (e in loadList("qs")) {
            val h = hostOf(e.url).removePrefix("www.")
            if (h.isEmpty()) continue
            sb.append(siteHtml(e.url, e.title.ifEmpty { h }))
        }
        return sb.toString()
    }

    private fun removeSite(url: String) {
        if (url.isEmpty()) return
        val own = loadList("qs")
        if (own.any { it.url == url }) {
            saveList("qs", own.filter { it.url != url })
        } else if (defaultSites.any { it.first == url }) {
            val hid = loadList("qh")
            if (hid.none { it.url == url }) {
                hid.add(Entry(url, ""))
                saveList("qh", hid)
            }
        }
        loadStart()
    }

    private var verifyDlg: FrameLayout? = null
    private var verifyWeb: android.webkit.WebView? = null
    private var verifyName = ""
    private val verifyQueue = ArrayList<Pair<String, String>>()

    private fun closeVerify() {
        val root = verifyDlg ?: return
        verifyDlg = null
        verifyName = ""
        try { CookieManager.getInstance().flush() } catch (_: Throwable) {}
        try { removeView(root) } catch (_: Throwable) {}
        try {
            val w = verifyWeb
            if (w != null) {
                w.stopLoading()
                (w.parent as? android.view.ViewGroup)?.removeView(w)
                w.destroy()
            }
        } catch (_: Throwable) {}
        verifyWeb = null
        SmartSearch.clearCache()
        val next = if (verifyQueue.isNotEmpty()) verifyQueue.removeAt(0) else null
        if (next != null) showVerify(next.first, next.second)
        else try { web.evaluateJavascript("if(window.afterVerify)afterVerify()", null) } catch (_: Throwable) {}
    }

    /** Shows a search engine's own page on the screen so the person can solve its check (captcha). The answer stays in the browser cookies and the hidden search uses it. */
    private fun showVerify(name: String, q: String) {
        if (verifyDlg != null) {
            if (name != verifyName && verifyQueue.none { it.first == name }) verifyQueue.add(Pair(name, q))
            return
        }
        val url = SmartSearch.verifyUrl(name, q) ?: return
        try {
            hideSheet()
            val tc = textCol()
            val root = FrameLayout(ctx)
            root.setBackgroundColor(if (light) 0xFFF7F5F0.toInt() else 0xFF0B0B0B.toInt())
            root.isClickable = true
            root.setPadding(0, dp(40), 0, 0)
            root.setOnApplyWindowInsetsListener { v, ins ->
                v.setPadding(0, maxOf(ins.systemWindowInsetTop, dp(24)), 0, ins.systemWindowInsetBottom)
                ins
            }
            val col = LinearLayout(ctx)
            col.orientation = LinearLayout.VERTICAL

            val bar = LinearLayout(ctx)
            bar.orientation = LinearLayout.HORIZONTAL
            bar.gravity = Gravity.CENTER_VERTICAL
            bar.setPadding(dp(16), 0, dp(10), 0)
            val title = TextView(ctx)
            title.text = "Verify \u00b7 $name"
            title.textSize = 16f
            title.typeface = Typeface.DEFAULT_BOLD
            title.setTextColor(tc)
            bar.addView(title, LinearLayout.LayoutParams(0, -2, 1f))
            val done = TextView(ctx)
            done.text = "Done"
            done.textSize = 14f
            done.typeface = Typeface.DEFAULT_BOLD
            done.setTextColor(tc)
            done.gravity = Gravity.CENTER
            done.setPadding(dp(22), 0, dp(22), 0)
            done.background = glass(-1)
            done.setOnClickListener { closeVerify() }
            bar.addView(done, LinearLayout.LayoutParams(-2, dp(42)))
            col.addView(bar, LinearLayout.LayoutParams(-1, dp(56)))

            val hint = TextView(ctx)
            hint.text = "Solve the check, then tap Done"
            hint.textSize = 12.5f
            hint.setTextColor(subCol())
            hint.setPadding(dp(18), 0, dp(18), dp(8))
            col.addView(hint, LinearLayout.LayoutParams(-1, -2))

            val wv = android.webkit.WebView(ctx)
            wv.settings.javaScriptEnabled = true
            wv.settings.domStorageEnabled = true
            wv.settings.userAgentString = SmartSearch.verifyUa
            try {
                CookieManager.getInstance().setAcceptCookie(true)
                CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true)
            } catch (_: Throwable) {}
            wv.webViewClient = android.webkit.WebViewClient()
            col.addView(wv, LinearLayout.LayoutParams(-1, 0, 1f))

            root.addView(col, FrameLayout.LayoutParams(-1, -1))
            addView(root, FrameLayout.LayoutParams(-1, -1))
            root.requestApplyInsets()
            verifyDlg = root
            verifyWeb = wv
            verifyName = name
            wv.loadUrl(url, mapOf("X-Requested-With" to ""))
        } catch (_: Throwable) {
            verifyDlg = null
        }
    }

    private var addDlg: FrameLayout? = null

    private fun closeAddSite() {
        val root = addDlg ?: return
        addDlg = null
        try {
            val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(root.windowToken, 0)
        } catch (_: Throwable) {
        }
        try { root.getChildAt(0)?.animate()?.scaleX(0.94f)?.scaleY(0.94f)?.setDuration(160)?.start() } catch (_: Throwable) {}
        root.animate().alpha(0f).setDuration(160).withEndAction {
            try { removeView(root) } catch (_: Throwable) {}
        }.start()
    }

    /** "Add website" box in the app's own glass style (no Android dialog). */
    private fun showAddSite() {
        if (addDlg != null) return
        try {
            hideSheet()
            val tc = textCol()
            val root = FrameLayout(ctx)
            root.setBackgroundColor(if (light) 0x66000000 else 0xAA000000.toInt())
            root.isClickable = true
            root.alpha = 0f
            root.setOnClickListener { closeAddSite() }

            val card = LinearLayout(ctx)
            card.orientation = LinearLayout.VERTICAL
            val base = GradientDrawable()
            base.setColor(dlgCol())
            base.cornerRadius = dp(28).toFloat()
            card.background = LayerDrawable(arrayOf<Drawable>(base, glass(28, frost = true)))
            card.setPadding(dp(20), dp(22), dp(20), dp(18))
            card.isClickable = true

            val title = TextView(ctx)
            title.text = t("addsite")
            title.textSize = 20f
            title.typeface = Typeface.DEFAULT_BOLD
            title.setTextColor(tc)
            val titleLp = LinearLayout.LayoutParams(-1, -2)
            titleLp.bottomMargin = dp(16)
            card.addView(title, titleLp)

            fun field(hint: String, ime: Int, type: Int): EditText {
                val e = EditText(ctx)
                e.hint = hint
                e.setSingleLine(true)
                e.inputType = type
                e.imeOptions = ime
                e.textSize = 15f
                e.setTextColor(tc)
                e.setHintTextColor(subCol())
                e.highlightColor = withAlpha(accent, 0.35f)
                e.gravity = Gravity.CENTER_VERTICAL
                e.setPadding(dp(18), 0, dp(18), 0)
                e.background = glass(-1)
                return e
            }
            val addr = field(t("addph"), EditorInfo.IME_ACTION_NEXT,
                InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
            val nm = field(t("addname"), EditorInfo.IME_ACTION_DONE,
                InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_WORDS)
            val f1 = LinearLayout.LayoutParams(-1, dp(50))
            f1.bottomMargin = dp(12)
            card.addView(addr, f1)
            card.addView(nm, LinearLayout.LayoutParams(-1, dp(50)))

            val err = TextView(ctx)
            err.text = t("addbad")
            err.textSize = 12.5f
            err.setTextColor(0xFFFF6B6B.toInt())
            err.visibility = View.GONE
            val errLp = LinearLayout.LayoutParams(-1, -2)
            errLp.topMargin = dp(10)
            errLp.leftMargin = dp(6)
            card.addView(err, errLp)

            val submit: () -> Unit = {
                val raw = addr.text.toString().trim()
                val valid = raw.isNotEmpty() && !raw.contains(' ') && (raw.contains('.') || raw.startsWith("http", true))
                val url = if (valid) normalize(raw) else ""
                val h = hostOf(url).removePrefix("www.")
                if (url.isEmpty() || !h.contains('.')) {
                    err.visibility = View.VISIBLE
                    buzz(card)
                } else {
                    val name = nm.text.toString().trim().ifEmpty {
                        h.substringBefore('.').replaceFirstChar { ch -> ch.uppercase() }
                    }
                    val l = loadList("qs")
                    l.add(Entry(url, name))
                    saveList("qs", l)
                    closeAddSite()
                    loadStart()
                }
            }
            nm.setOnEditorActionListener { _, id, _ ->
                if (id == EditorInfo.IME_ACTION_DONE) { submit(); true } else false
            }
            addr.addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
                override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) { err.visibility = View.GONE }
                override fun afterTextChanged(s: Editable?) {}
            })

            fun btn(label: String, bg: Drawable, onTap: () -> Unit): TextView {
                val v = TextView(ctx)
                v.text = label
                v.textSize = 15f
                v.typeface = Typeface.DEFAULT_BOLD
                v.setTextColor(tc)
                v.gravity = Gravity.CENTER
                v.setPadding(dp(26), 0, dp(26), 0)
                v.background = bg
                pressable(v, onTap)
                return v
            }
            val row = LinearLayout(ctx)
            row.orientation = LinearLayout.HORIZONTAL
            row.gravity = Gravity.END
            val no = btn(t("addno"), glass(-1, frost = true)) { closeAddSite() }
            val ok = btn(t("addok"), glass(-1, tint = accent, frost = true)) { submit() }
            row.addView(no, LinearLayout.LayoutParams(-2, dp(46)))
            val okLp = LinearLayout.LayoutParams(-2, dp(46))
            okLp.leftMargin = dp(10)
            row.addView(ok, okLp)
            val rowLp = LinearLayout.LayoutParams(-1, -2)
            rowLp.topMargin = dp(18)
            card.addView(row, rowLp)

            val cardLp = FrameLayout.LayoutParams(-1, -2, Gravity.TOP)
            cardLp.leftMargin = dp(22)
            cardLp.rightMargin = dp(22)
            cardLp.topMargin = dp(150)
            root.addView(card, cardLp)
            addView(root, FrameLayout.LayoutParams(-1, -1))
            addDlg = root

            card.scaleX = 0.92f
            card.scaleY = 0.92f
            card.animate().scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(OvershootInterpolator(1.2f)).start()
            root.animate().alpha(1f).setDuration(180).start()
            addr.requestFocus()
            addr.post {
                try {
                    val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                    imm.showSoftInput(addr, InputMethodManager.SHOW_IMPLICIT)
                } catch (_: Throwable) {
                }
            }
        } catch (_: Throwable) {
            addDlg = null
            Toast.makeText(ctx, t("addbad"), Toast.LENGTH_SHORT).show()
        }
    }

    // ------------------------------------------------------------ download dialog (part 2)

    private var dlDlg: FrameLayout? = null

    private fun closeDownload() {
        val root = dlDlg ?: return
        dlDlg = null
        try {
            val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(root.windowToken, 0)
        } catch (_: Throwable) {
        }
        try { root.getChildAt(0)?.animate()?.scaleX(0.94f)?.scaleY(0.94f)?.setDuration(160)?.start() } catch (_: Throwable) {}
        root.animate().alpha(0f).setDuration(160).withEndAction {
            try { removeView(root) } catch (_: Throwable) {}
        }.start()
    }

    /** "Download file!" box in the app's own glass style. Collects the settings and hands them to [Downloads]. */
    private fun showDownload(h: Hit) {
        if (dlDlg != null) return
        try {
            hideSheet()
            val tc = textCol()
            val sc = subCol()
            val ref = h.ref.ifBlank { pageUrl }
            val isM3u8 = h.kind == "m3u8" || h.kind == "m3u8m"
            val speeds = longArrayOf(8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 0)
                .map { if (it == 0L) 0L else it * 1024L }

            // ---- what the person chose
            var pr: Probe? = null
            var total = -1L
            var resume = 0                      // 0 = checking, 1 = yes, 2 = no
            var ext = if (isM3u8) "ts" else h.ext.ifBlank { fileOf(h).substringAfterLast('.', "mp4").lowercase() }
            var pick = ""
            var wifi = false
            var retry = true
            var parts = 8
            var speedIdx = speeds.size - 1
            var useTitle = h.title.isNotBlank() && h.kind != "doc"
            var nameEdited = false
            var progSet = false
            var refreshInfo: () -> Unit = {}
            var fillVariants: () -> Unit = {}

            // ---- window
            val root = FrameLayout(ctx)
            root.setBackgroundColor(if (light) 0x66000000 else 0xAA000000.toInt())
            root.isClickable = true
            root.alpha = 0f
            root.setOnClickListener { closeDownload() }

            val card = LinearLayout(ctx)
            card.orientation = LinearLayout.VERTICAL
            val base = GradientDrawable()
            base.setColor(dlgCol())
            base.cornerRadius = dp(28).toFloat()
            card.background = LayerDrawable(arrayOf<Drawable>(base, glass(28, frost = true)))
            card.setPadding(dp(20), dp(16), dp(20), dp(16))
            card.isClickable = true

            fun tv(txt: CharSequence, size: Float, col: Int, bold: Boolean = false): TextView {
                val v = TextView(ctx)
                v.text = txt
                v.textSize = size
                v.setTextColor(col)
                if (bold) v.typeface = Typeface.DEFAULT_BOLD
                return v
            }

            fun field(): EditText {
                val e = EditText(ctx)
                e.setSingleLine(true)
                e.inputType = InputType.TYPE_CLASS_TEXT
                e.imeOptions = EditorInfo.IME_ACTION_DONE
                e.textSize = 15f
                e.setTextColor(tc)
                e.setHintTextColor(sc)
                e.highlightColor = withAlpha(accent, 0.35f)
                e.gravity = Gravity.CENTER_VERTICAL
                e.setPadding(dp(18), 0, dp(18), 0)
                e.background = glass(-1)
                return e
            }

            fun icon(kind: Int, desc: String, onTap: () -> Unit): Ico {
                val b = Ico(ctx, kind, desc)
                b.tint(tc)
                b.glowColor(glowCol())
                b.setOnClickListener { onTap() }
                return b
            }

            // ---- header: title + storage info button
            val head = LinearLayout(ctx)
            head.orientation = LinearLayout.HORIZONTAL
            head.gravity = Gravity.CENTER_VERTICAL
            head.addView(tv(t("dl_title"), 20f, tc, true), LinearLayout.LayoutParams(0, -2, 1f))
            val storBtn = icon(I_STORAGE, t("dl_storage")) {}
            head.addView(storBtn, LinearLayout.LayoutParams(dp(44), dp(44)))
            card.addView(head, LinearLayout.LayoutParams(-1, -2))

            val scroll = ScrollView(ctx)
            scroll.isVerticalScrollBarEnabled = false
            val body = LinearLayout(ctx)
            body.orientation = LinearLayout.VERTICAL
            scroll.addView(body, FrameLayout.LayoutParams(-1, -2))
            card.addView(scroll, LinearLayout.LayoutParams(-1, 0, 1f))

            fun add(v: View, top: Int) {
                val lp = LinearLayout.LayoutParams(-1, -2)
                lp.topMargin = dp(top)
                body.addView(v, lp)
            }

            // ---- views that the helper functions below update
            val storPanel = LinearLayout(ctx)
            storPanel.orientation = LinearLayout.VERTICAL
            storPanel.setPadding(dp(14), dp(12), dp(14), dp(12))
            storPanel.background = glass(16)
            storPanel.visibility = View.GONE
            val storTxt = tv("", 13f, sc)
            val bar = LinearLayout(ctx)
            bar.orientation = LinearLayout.HORIZONTAL
            val barUsed = View(ctx)
            val barFree = View(ctx)
            val bu = GradientDrawable(); bu.setColor(accent); bu.cornerRadius = dp(3).toFloat()
            val bf = GradientDrawable(); bf.setColor(lineCol()); bf.cornerRadius = dp(3).toFloat()
            barUsed.background = bu
            barFree.background = bf
            bar.addView(barUsed, LinearLayout.LayoutParams(0, dp(6), 1f))
            bar.addView(barFree, LinearLayout.LayoutParams(0, dp(6), 1f))
            storPanel.addView(storTxt, LinearLayout.LayoutParams(-1, -2))
            val barLp = LinearLayout.LayoutParams(-1, dp(6))
            barLp.topMargin = dp(8)
            storPanel.addView(bar, barLp)

            val linkLbl = tv("", 13.5f, sc)
            val errTv = tv("", 12.5f, 0xFFFF6B6B.toInt())
            errTv.visibility = View.GONE
            val nameBox = field()
            val extTv = tv(ext, 14f, accent, true)
            val sizeTv = tv("", 13.5f, sc)
            val storTv = tv("", 13.5f, sc)
            val warnTv = tv(t("dl_nospace"), 12.5f, 0xFFFF6B6B.toInt())
            warnTv.visibility = View.GONE
            val subBox = field()
            subBox.setText(prefs.getString("dl_sub", "Onair")?.ifBlank { "Onair" } ?: "Onair")
            val partsTv = tv("", 14f, tc)
            val speedTv = tv("", 14f, tc)
            val qBox = LinearLayout(ctx)
            qBox.orientation = LinearLayout.VERTICAL
            qBox.visibility = View.GONE
            val qRow = LinearLayout(ctx)
            qRow.orientation = LinearLayout.HORIZONTAL

            // ---- helper functions
            fun speedText(b: Long): String =
                if (b <= 0L) "MAX" else if (b >= 1048576L) (b / 1048576L).toString() + "MB/s" else (b / 1024L).toString() + "KB/s"

            fun resumeText(): CharSequence {
                val word = when (resume) { 1 -> t("dl_yes"); 2 -> t("dl_no"); else -> "..." }
                val col = when (resume) { 1 -> 0xFF7CCB8B.toInt(); 2 -> 0xFFFF9F6B.toInt(); else -> sc }
                val full = t("dl_link") + " (" + t("dl_resume") + ": "
                val sb = android.text.SpannableStringBuilder(full + word + ")")
                sb.setSpan(android.text.style.ForegroundColorSpan(col), full.length, full.length + word.length,
                    android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                return sb
            }

            fun applyName() {
                if (nameEdited) return
                val fb = fileOf(h).substringBeforeLast('.').ifBlank { if (h.kind == "doc") h.title.ifBlank { hostOf(h.url) } else hostOf(h.url) }
                val n = if (useTitle && h.title.isNotBlank()) h.title
                else (pr?.name?.takeIf { it.isNotBlank() } ?: fb)
                progSet = true
                nameBox.setText(n.take(100))
                progSet = false
            }

            refreshInfo = {
                val st = Downloads.storage()
                val tot = st[0]
                val free = st[1]
                val used = (tot - free).coerceAtLeast(0L)
                val approx = if (pr?.hls == true && total > 0) "~ " else ""
                sizeTv.text = t("dl_size") + ": " +
                    (if (total > 0) approx + Downloads.size(total) else if (pr == null) t("dl_checking") else t("dl_unknown"))
                val low = total > 0 && free in 1 until total
                if (tot > 0) {
                    val pct = String.format(java.util.Locale.US, "%.1f", free * 1000L / tot / 10.0)
                    storTv.text = t("dl_storage") + ": " + Downloads.size(free) + " / " + Downloads.size(tot) + ", " + pct + "% " + t("dl_free")
                    storTxt.text = t("dl_folder") + ": Download/" + subBox.text.toString().trim().ifBlank { "Onair" } + "\n" +
                        t("dl_total") + ": " + Downloads.size(tot) + "   " + t("dl_used") + ": " + Downloads.size(used) +
                        "   " + t("dl_free") + ": " + Downloads.size(free)
                    (barUsed.layoutParams as LinearLayout.LayoutParams).weight = used.toFloat().coerceAtLeast(1f)
                    (barFree.layoutParams as LinearLayout.LayoutParams).weight = free.toFloat().coerceAtLeast(1f)
                    bar.requestLayout()
                } else {
                    storTv.text = ""
                }
                storTv.setTextColor(if (low) 0xFFFF6B6B.toInt() else sc)
                warnTv.visibility = if (low) View.VISIBLE else View.GONE
            }

            fillVariants = {
                val p = pr
                val dur = p?.duration ?: 0.0
                val vs = p?.variants?.sortedByDescending { it.bandwidth } ?: emptyList()
                if (vs.size < 2) {
                    qBox.visibility = View.GONE
                } else {
                    qBox.visibility = View.VISIBLE
                    qRow.removeAllViews()
                    for (v in vs) {
                        val hgt = v.res.substringAfter('x', "").toIntOrNull()
                        val lbl = if (hgt != null) qLabel(hgt) else (v.bandwidth / 1000L).toString() + "kbps"
                        val c = chip(lbl, v.url == pick)
                        c.textSize = 13f
                        c.setPadding(dp(14), dp(8), dp(14), dp(8))
                        pressable(c) {
                            pick = v.url
                            total = if (v.bandwidth > 0 && dur > 0) (v.bandwidth * dur / 8).toLong() else -1L
                            refreshInfo()
                            fillVariants()
                        }
                        val lp = LinearLayout.LayoutParams(-2, -2)
                        lp.rightMargin = dp(8)
                        qRow.addView(c, lp)
                    }
                }
            }

            fun toggleRow(txt: String, init: Boolean, change: (Boolean) -> Unit): View {
                val row = LinearLayout(ctx)
                row.orientation = LinearLayout.HORIZONTAL
                row.gravity = Gravity.CENTER_VERTICAL
                row.setPadding(0, dp(6), 0, dp(6))
                row.addView(tv(txt, 15f, tc), LinearLayout.LayoutParams(0, -2, 1f))
                val track = FrameLayout(ctx)
                val thumb = View(ctx)
                var on = init
                fun paint(anim: Boolean) {
                    val g = GradientDrawable()
                    g.cornerRadius = dp(14).toFloat()
                    g.setColor(if (on) withAlpha(accent, 0.35f) else if (light) 0x14000000 else 0x1FFFFFFF)
                    g.setStroke(dp(1), if (on) withAlpha(accent, 0.7f) else lineCol())
                    track.background = g
                    val tg = GradientDrawable()
                    tg.shape = GradientDrawable.OVAL
                    tg.setColor(if (on) accent else sc)
                    thumb.background = tg
                    val x = if (on) dp(22).toFloat() else 0f
                    if (anim) thumb.animate().translationX(x).setDuration(180).setInterpolator(DecelerateInterpolator()).start()
                    else thumb.translationX = x
                }
                val tlp = FrameLayout.LayoutParams(dp(22), dp(22))
                tlp.gravity = Gravity.CENTER_VERTICAL
                tlp.leftMargin = dp(3)
                track.addView(thumb, tlp)
                paint(false)
                row.addView(track, LinearLayout.LayoutParams(dp(52), dp(28)))
                pressable(row) { on = !on; paint(true); change(on) }
                return row
            }

            fun seek(max: Int, init: Int, change: (Int) -> Unit): android.widget.SeekBar {
                val sb = android.widget.SeekBar(ctx)
                sb.max = max
                sb.progress = init
                val cs = android.content.res.ColorStateList.valueOf(accent)
                sb.progressTintList = cs
                sb.thumbTintList = cs
                sb.progressBackgroundTintList = android.content.res.ColorStateList.valueOf(lineCol())
                sb.setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(s: android.widget.SeekBar?, p: Int, fromUser: Boolean) { change(p) }
                    override fun onStartTrackingTouch(s: android.widget.SeekBar?) {}
                    override fun onStopTrackingTouch(s: android.widget.SeekBar?) {}
                })
                return sb
            }

            fun submit(startNow: Boolean) {
                val st = Downloads.storage()
                if (total > 0 && st[1] in 1 until total) {
                    warnTv.visibility = View.VISIBLE
                    buzz(card)
                    return
                }
                try {
                    val req = DlRequest(
                        url = h.url,
                        name = nameBox.text.toString().trim().ifBlank { "video" },
                        ext = ext,
                        ref = ref,
                        ua = curUa,
                        parts = parts,
                        limitBps = speeds[speedIdx],
                        wifiOnly = wifi,
                        retry = retry,
                        subDir = subBox.text.toString().trim().ifBlank { "Onair" },
                        hls = pr?.hls ?: isM3u8,
                        hlsPick = pick,
                        incog = undercover,
                        cookie = if (undercover) (cookieNow(h.url) ?: "") else ""
                    )
                    Downloads.add(req, startNow)
                    try { prefs.edit().putString("dl_sub", req.subDir).apply() } catch (_: Throwable) {}
                    Toast.makeText(ctx, t(if (startNow) "dl_started" else "dl_added"), Toast.LENGTH_SHORT).show()
                    closeDownload()
                } catch (_: Throwable) {
                    Toast.makeText(ctx, t("dl_failed"), Toast.LENGTH_SHORT).show()
                }
            }

            // ---- link
            val linkHead = LinearLayout(ctx)
            linkHead.orientation = LinearLayout.HORIZONTAL
            linkHead.gravity = Gravity.CENTER_VERTICAL
            linkHead.addView(linkLbl, LinearLayout.LayoutParams(0, -2, 1f))
            val shownLink = h.shown.ifBlank { h.url }
            linkHead.addView(icon(I_COPY, t("copy")) { copyLink(shownLink) }, LinearLayout.LayoutParams(dp(44), dp(44)))
            linkHead.addView(icon(I_PLAY, "Play") {
                closeDownload()
                if (h.url.startsWith("local:")) onPlay(Uri.fromFile(java.io.File(h.url.removePrefix("local:"))).toString(), "", curUa, nameOf(h))
                else play(h)
            }, LinearLayout.LayoutParams(dp(44), dp(44)))
            linkHead.addView(icon(I_SHARE, t("dl_share")) {
                try {
                    val i = Intent(Intent.ACTION_SEND)
                    i.type = "text/plain"
                    i.putExtra(Intent.EXTRA_TEXT, shownLink)
                    val ch = Intent.createChooser(i, null)
                    ch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(ch)
                } catch (_: Throwable) {
                }
            }, LinearLayout.LayoutParams(dp(44), dp(44)))
            add(storPanel, 6)
            add(linkHead, 10)
            val linkTv = tv(shownLink, 12f, sc)
            linkTv.maxLines = 4
            linkTv.ellipsize = TextUtils.TruncateAt.END
            linkTv.setPadding(dp(14), dp(10), dp(14), dp(10))
            linkTv.background = glass(14)
            add(linkTv, 2)
            add(errTv, 6)

            // ---- name + format
            add(tv(t("dl_saveas"), 13.5f, sc), 14)
            val nameRow = LinearLayout(ctx)
            nameRow.orientation = LinearLayout.HORIZONTAL
            nameRow.gravity = Gravity.CENTER_VERTICAL
            nameRow.addView(nameBox, LinearLayout.LayoutParams(0, dp(50), 1f))
            extTv.setPadding(dp(14), 0, dp(4), 0)
            nameRow.addView(extTv, LinearLayout.LayoutParams(-2, -2))
            add(nameRow, 6)
            nameBox.addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
                override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) { if (!progSet) nameEdited = true }
                override fun afterTextChanged(s: Editable?) {}
            })

            // ---- quality (streams with more than one quality)
            qBox.addView(tv(t("dl_quality"), 13.5f, sc), LinearLayout.LayoutParams(-1, -2))
            val qScroll = android.widget.HorizontalScrollView(ctx)
            qScroll.isHorizontalScrollBarEnabled = false
            qScroll.addView(qRow)
            val qLp = LinearLayout.LayoutParams(-1, -2)
            qLp.topMargin = dp(6)
            qBox.addView(qScroll, qLp)
            add(qBox, 14)

            // ---- size + storage
            add(sizeTv, 14)
            add(storTv, 4)
            add(warnTv, 4)

            // ---- folder
            add(tv(t("dl_folder"), 13.5f, sc), 14)
            val folderRow = LinearLayout(ctx)
            folderRow.orientation = LinearLayout.HORIZONTAL
            folderRow.gravity = Gravity.CENTER_VERTICAL
            folderRow.addView(tv("Download /", 14f, sc), LinearLayout.LayoutParams(-2, -2))
            val fLp = LinearLayout.LayoutParams(0, dp(46), 1f)
            fLp.leftMargin = dp(10)
            folderRow.addView(subBox, fLp)
            add(folderRow, 6)

            // ---- switches
            if (h.title.isNotBlank()) {
                add(toggleRow(t("dl_usetitle"), useTitle) { useTitle = it; nameEdited = false; applyName() }, 12)
            }
            add(toggleRow(t("dl_wifi"), false) { wifi = it }, if (h.title.isNotBlank()) 0 else 12)
            add(toggleRow(t("dl_retry"), true) { retry = it }, 0)

            // ---- parts + speed limit
            val partsSeek = seek(if (isM3u8) 11 else 31, parts - 1) { p ->
                parts = p + 1
                partsTv.text = t("dl_parts") + ": " + parts
            }
            partsTv.text = t("dl_parts") + ": " + parts
            add(partsTv, 14)
            add(partsSeek, 2)
            val speedSeek = seek(speeds.size - 1, speedIdx) { p ->
                speedIdx = p
                speedTv.text = t("dl_limit") + ": " + speedText(speeds[p])
            }
            speedTv.text = t("dl_limit") + ": " + speedText(speeds[speedIdx])
            add(speedTv, 10)
            add(speedSeek, 2)

            // ---- buttons
            fun btn(label: String, bg: Drawable, onTap: () -> Unit): TextView {
                val v = tv(label, 15f, tc, true)
                v.gravity = Gravity.CENTER
                v.setPadding(dp(18), 0, dp(18), 0)
                v.background = bg
                pressable(v, onTap)
                return v
            }
            val btnRow = LinearLayout(ctx)
            btnRow.orientation = LinearLayout.HORIZONTAL
            btnRow.gravity = Gravity.CENTER_VERTICAL
            btnRow.addView(btn(t("dl_add"), glass(-1, frost = true)) { submit(false) }, LinearLayout.LayoutParams(-2, dp(46)))
            btnRow.addView(View(ctx), LinearLayout.LayoutParams(0, 1, 1f))
            btnRow.addView(btn(t("dl_cancel"), glass(-1, frost = true)) { closeDownload() }, LinearLayout.LayoutParams(-2, dp(46)))
            val startLp = LinearLayout.LayoutParams(-2, dp(46))
            startLp.leftMargin = dp(10)
            btnRow.addView(btn(t("dl_start"), glass(-1, tint = accent, frost = true)) { submit(true) }, startLp)
            val btnLp = LinearLayout.LayoutParams(-1, -2)
            btnLp.topMargin = dp(14)
            card.addView(btnRow, btnLp)

            storBtn.setOnClickListener {
                storPanel.visibility = if (storPanel.visibility == View.VISIBLE) View.GONE else View.VISIBLE
                refreshInfo()
            }
            subBox.addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, st: Int, c: Int, a: Int) {}
                override fun onTextChanged(s: CharSequence?, st: Int, b: Int, c: Int) { refreshInfo() }
                override fun afterTextChanged(s: Editable?) {}
            })

            // ---- show it
            val cardLp = FrameLayout.LayoutParams(-1, -2, Gravity.CENTER)
            cardLp.leftMargin = dp(16)
            cardLp.rightMargin = dp(16)
            cardLp.topMargin = dp(48)
            cardLp.bottomMargin = dp(48)
            root.addView(card, cardLp)
            addView(root, FrameLayout.LayoutParams(-1, -1))
            dlDlg = root
            // Fix the box size after its first layout, so the keyboard never makes it smaller
            // (the content inside scrolls; the box stays above the keyboard's usual height)
            var locked = false
            card.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                if (!locked && card.height > 0 && dlDlg === root) {
                    locked = true
                    val full = if (baseH > 0) baseH else root.height
                    val lock = min(card.height, (full * 0.58f).toInt())
                    val centre = (full - lock) / 2
                    val top = min(centre, max(dp(48), (full * 0.60f).toInt() - lock))
                    val lp = FrameLayout.LayoutParams(-1, lock, Gravity.TOP)
                    lp.leftMargin = dp(16)
                    lp.rightMargin = dp(16)
                    lp.topMargin = top
                    card.post { card.layoutParams = lp }
                }
            }
            card.scaleX = 0.92f
            card.scaleY = 0.92f
            card.animate().scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(OvershootInterpolator(1.2f)).start()
            root.animate().alpha(1f).setDuration(180).start()

            linkLbl.text = resumeText()
            applyName()
            refreshInfo()

            // ---- look at the link (size, resume support, name, qualities)
            Downloads.probe(h.url, ref, curUa, if (undercover) (cookieNow(h.url) ?: "") else null) { p ->
                if (dlDlg !== root) return@probe
                pr = p
                if (!p.ok) {
                    resume = 2
                    errTv.text = p.error
                    errTv.visibility = View.VISIBLE
                } else {
                    resume = if (p.resume) 1 else 2
                    total = p.size
                    if (p.ext.isNotBlank() && !(p.ext == "bin" && h.ext.isNotBlank())) { ext = p.ext; extTv.text = ext }
                    if (p.hls) {
                        parts = parts.coerceAtMost(12)
                        partsSeek.max = 11
                        partsSeek.progress = parts - 1
                        val vs = p.variants.sortedByDescending { it.bandwidth }
                        if (vs.size >= 2) pick = vs[0].url
                        fillVariants()
                    }
                    applyName()
                }
                linkLbl.text = resumeText()
                refreshInfo()
            }
        } catch (_: Throwable) {
            dlDlg = null
            Toast.makeText(ctx, t("dl_failed"), Toast.LENGTH_SHORT).show()
        }
    }

    private fun startAction(name: String, arg: String = "") {
        when (name) {
            "bookmarks" -> showSheet(SM_BOOKMARKS)
            "undercover" -> newTab(true)
            "history" -> showSheet(SM_HISTORY)
            "speed" -> openSpeed()
            "settings" -> showSheet(SM_MENU)
            "adblock" -> toggleAds()
            "videos" ->
                if (hits.isEmpty()) Toast.makeText(ctx, t("none"), Toast.LENGTH_LONG).show() else showSheet(SM_VIDEOS)
            "voice" -> startVoice()
            "addsite" -> showAddSite()
            "delsite" -> removeSite(arg)
        }
    }

    /** Voice search: opens the phone's own speech screen and searches what was said. */
    // Full-screen video turns the phone sideways (landscape) and hides the system bars; leaving full screen puts everything back.
    private var prevOrient = -2
    private fun videoLandscape(on: Boolean) {
        try {
            val a = ctx as? android.app.Activity ?: return
            val c = androidx.core.view.WindowInsetsControllerCompat(a.window, a.window.decorView)
            if (on) {
                if (prevOrient == -2) prevOrient = a.requestedOrientation
                a.requestedOrientation = android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                c.systemBarsBehavior = androidx.core.view.WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                c.hide(androidx.core.view.WindowInsetsCompat.Type.systemBars())
            } else {
                a.requestedOrientation = if (prevOrient != -2) prevOrient else android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                prevOrient = -2
                c.show(androidx.core.view.WindowInsetsCompat.Type.systemBars())
            }
        } catch (_: Throwable) {
        }
    }

    private fun startVoice() {
        val act = ctx as? ComponentActivity
        if (act == null) {
            Toast.makeText(ctx, t("voicena"), Toast.LENGTH_SHORT).show()
            return
        }
        try {
            if (voiceLauncher == null) {
                voiceLauncher = act.activityResultRegistry.register(
                    "onair_voice", ActivityResultContracts.StartActivityForResult()
                ) { r ->
                    val said = r.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                        ?.firstOrNull()?.trim().orEmpty()
                    if (said.isNotEmpty()) web.loadUrl(normalize(said))
                }
            }
            val i = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            voiceLauncher?.launch(i)
        } catch (_: Throwable) {
            Toast.makeText(ctx, t("voicena"), Toast.LENGTH_SHORT).show()
        }
    }

    // ------------------------------------------------------------ find in page, share, ad blocking, dark mode

    private fun showFind() {
        hideSheet()
        val tc = textCol()
        findBar.background = glass()
        findBox.setTextColor(tc)
        findBox.setHintTextColor(subCol())
        findBox.hint = t("findph")
        findCount.setTextColor(subCol())
        for (b in listOf(findPrev, findNext, findClose)) b.setTextColor(tc)
        findBar.visibility = View.VISIBLE
        findBox.requestFocus()
        findBox.post {
            try {
                val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                imm.showSoftInput(findBox, InputMethodManager.SHOW_IMPLICIT)
            } catch (_: Throwable) {
            }
        }
    }

    private fun hideFind() {
        try { web.clearMatches() } catch (_: Throwable) {}
        findBox.setText("")
        findCount.text = ""
        findBar.visibility = View.GONE
        try {
            val imm = ctx.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.hideSoftInputFromWindow(findBox.windowToken, 0)
        } catch (_: Throwable) {
        }
        web.requestFocus()
    }

    private fun shareLink() {
        hideSheet()
        if (isStart(pageUrl) || pageUrl.isEmpty()) return
        try {
            val i = Intent(Intent.ACTION_SEND)
                .setType("text/plain")
                .putExtra(Intent.EXTRA_TEXT, pageUrl)
            ctx.startActivity(Intent.createChooser(i, null))
        } catch (_: Throwable) {
        }
    }

    private fun toggleAds() {
        adsOn = !adsOn
        adsExplicitOff = !adsOn
        prefs.edit().putBoolean("ads", adsOn).apply()
        hideSheet()
        web.reload()
    }

    private fun darkSupported(): Boolean =
        try { WebViewFeature.isFeatureSupported(WebViewFeature.ALGORITHMIC_DARKENING) } catch (_: Throwable) { false }

    private fun applyDark() {
        try {
            if (darkSupported()) WebSettingsCompat.setAlgorithmicDarkeningAllowed(web.settings, darkOn)
        } catch (_: Throwable) {
        }
    }

    private fun toggleDark() {
        darkOn = !darkOn
        prefs.edit().putBoolean("dark", darkOn).apply()
        applyDark()
        hideSheet()
        web.reload()
    }

    // ------------------------------------------------------------ built-in pages (start page, error page)

    private fun hex(c: Int): String = String.format("#%06X", 0xFFFFFF and c)

    private fun enc(s: String): String = TextUtils.htmlEncode(s)

    private fun startResponse(path: String): WebResourceResponse {
        return if (path.isEmpty() || path == "/") {
            WebResourceResponse("text/html", "utf-8", ByteArrayInputStream(startHtml().toByteArray(Charsets.UTF_8)))
        } else {
            WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        }
    }

    private fun isMono(): Boolean = (accent and 0xFFFFFF) == (textCol() and 0xFFFFFF)

    private fun pageCss(): String {
        val bg = hex(bgCol())
        val tx = hex(textCol())
        val mu = hex(subCol())
        val ac = hex(accent)
        val rgb = Color.red(accent).toString() + "," + Color.green(accent) + "," + Color.blue(accent)
        val bd = if (light) "rgba(0,0,0,.12)" else "rgba(255,255,255,.13)"
        val glassBg = if (light) "linear-gradient(150deg,rgba(255,255,255,.9),rgba(255,255,255,.5) 60%)"
        else "linear-gradient(150deg,rgba(255,255,255,.12),rgba(255,255,255,.03) 60%)"
        val sh = if (light) "inset 0 1px 0 #fff,inset 0 -8px 16px rgba(0,0,0,.04),0 10px 24px -12px rgba(0,0,0,.3)"
        else "inset 0 1px 0 rgba(255,255,255,.28),inset 0 -8px 16px rgba(0,0,0,.25),0 10px 24px -8px rgba(0,0,0,.8)"
        val ibg = if (light) "rgba(0,0,0,.05)" else "rgba(255,255,255,.07)"
        val a1 = if (light) ".12" else ".16"
        val a2 = if (light) ".07" else ".09"
        val g1 = if (isMono()) (if (light) "#ffffff" else "#272727") else "rgba($rgb,$a1)"
        val g2 = if (isMono()) (if (light) "#e4e1d9" else "#1b1b1b") else "rgba($rgb,$a2)"
        val glowC = if (light) "rgba($rgb,.30)" else "rgba($rgb,.45)"
        return """
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html{-webkit-text-size-adjust:100%}
body{margin:0;min-height:100vh;color:$tx;font-family:Inter,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;padding:30px 20px 48px;background:radial-gradient(800px 420px at 10% -5%,$g1,transparent 60%),radial-gradient(600px 400px at 100% 100%,$g2,transparent 60%),$bg;background-attachment:fixed}
h1{font-size:30px;line-height:1.1;font-weight:650;letter-spacing:-.02em;margin:20px 0 10px}
p{margin:0 0 26px;color:$mu;font-size:14.5px;line-height:1.6;max-width:44ch}
.s{position:relative;margin:0 0 22px}
.s svg{position:absolute;left:18px;top:50%;width:20px;height:20px;margin-top:-10px;stroke:$mu;fill:none;stroke-width:1.8;stroke-linecap:round;pointer-events:none}
input{width:100%;height:52px;border-radius:26px;border:1px solid $bd;background:$glassBg;color:$tx;font:inherit;font-size:16px;padding:0 20px 0 50px;outline:none;box-shadow:$sh;transition:border-color .2s,box-shadow .25s}
input::placeholder{color:$mu}
input::-webkit-search-cancel-button{display:none}
input:focus{border-color:$ac;box-shadow:0 0 0 1px $ac,0 0 28px -4px $glowC}
.g{display:grid;grid-template-columns:1fr 1fr;gap:12px}
.c{display:flex;align-items:center;gap:12px;padding:13px 14px;border-radius:20px;border:1px solid $bd;background:$glassBg;color:$tx;text-decoration:none;font-size:15px;font-weight:500;box-shadow:$sh;transition:transform .15s,box-shadow .2s}
.c:active{transform:scale(.96);box-shadow:inset 0 3px 8px rgba(0,0,0,.35),0 0 22px -4px $glowC}
.c i{flex:none;width:38px;height:38px;border-radius:50%;display:grid;place-items:center;border:1px solid $bd;background:$ibg;color:$ac}
.c i svg,.big svg{width:20px;height:20px;stroke:currentColor;fill:none;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
.big{width:60px;height:60px;border-radius:50%;display:grid;place-items:center;margin:34px 0 14px;border:1px solid $bd;background:$glassBg;box-shadow:$sh,0 0 34px -6px $glowC;color:$ac}
.big svg{width:28px;height:28px}
.b{display:inline-flex;align-items:center;justify-content:center;height:48px;padding:0 28px;border-radius:24px;border:1px solid rgba($rgb,.5);background:rgba($rgb,.16);color:$tx;font-weight:600;font-size:15px;text-decoration:none;box-shadow:0 0 26px -6px $glowC;transition:transform .15s}
.b:active{transform:scale(.96)}
@keyframes up{from{opacity:0;transform:translateY(14px)}to{opacity:1;transform:none}}
h1,p,.s,.c,.big,.b{animation:up .5s cubic-bezier(.2,.7,.2,1) backwards}
p{animation-delay:.05s}.s{animation-delay:.1s}
.c:nth-child(1){animation-delay:.15s}.c:nth-child(2){animation-delay:.19s}.c:nth-child(3){animation-delay:.23s}
.c:nth-child(4){animation-delay:.27s}.c:nth-child(5){animation-delay:.31s}.c:nth-child(6){animation-delay:.35s}
@media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
"""
    }

    private fun pageHead(extra: String = ""): String =
        "<!DOCTYPE html><html><head><meta charset='utf-8'>" +
            "<meta name='viewport' content='width=device-width,initial-scale=1'>" +
            "<meta name='color-scheme' content='" + (if (light) "light" else "dark") + "'>" +
            "<title>Onair</title><style>" + pageCss() + extra + "</style></head><body>"

    private fun startCss(): String {
        val bg = hex(bgCol())
        val tx = hex(textCol())
        val mu = hex(subCol())
        val ac = hex(accent)
        val rgb = Color.red(accent).toString() + "," + Color.green(accent) + "," + Color.blue(accent)
        val w = if (light) "0,0,0" else "255,255,255"      // light edges of the glass
        val shd = if (light) "255,255,255" else "0,0,0"    // shaded side of the glass
        val bd = if (light) "rgba(0,0,0,.12)" else "rgba(255,255,255,.13)"
        val glassBg = if (light) "linear-gradient(150deg,rgba(255,255,255,.9),rgba(255,255,255,.5) 60%)"
        else "linear-gradient(150deg,rgba(255,255,255,.12),rgba(255,255,255,.03) 60%)"
        val bsh = if (light) "inset 0 1px 0 #fff,inset 0 -8px 16px rgba(0,0,0,.04),0 10px 24px -12px rgba(0,0,0,.3)"
        else "inset 0 1px 0 rgba(255,255,255,.28),inset 0 -8px 16px rgba(0,0,0,.25),0 10px 24px -8px rgba(0,0,0,.8)"
        val ibg = if (light) "rgba(0,0,0,.05)" else "rgba(255,255,255,.07)"
        val bp = if (introHome) 28 else 96   // extra room so the bottom bar does not cover the links
        return """
body{padding:64px 18px ${bp}px;overflow-x:hidden;background:transparent}
a{color:inherit;text-decoration:none}
.fx{position:relative;overflow:hidden;transition:transform .15s,box-shadow .2s}
.fx:active{transform:scale(.96)}
.gl{border:1px solid $bd;background:$glassBg;box-shadow:$bsh}
.hd{display:flex;align-items:center;justify-content:space-between;margin-top:2px}
.bm{color:$tx;opacity:.92}.bm svg{display:block;height:22px;width:auto;fill:currentColor}
.t{font-size:46px;line-height:1;font-weight:600;letter-spacing:-.035em}
.st{margin-top:9px;color:$mu;font-size:15px}
.tg{margin-top:8px;color:$mu;font-size:11.5px;font-weight:500;letter-spacing:.06em}
.gear{flex:none;width:40px;height:40px;border-radius:50%;display:grid;place-items:center;color:$tx}
.gear svg,.si svg{width:18px;height:18px;stroke:currentColor;fill:none;stroke-width:1.7;stroke-linecap:round;stroke-linejoin:round}
.main{display:grid;grid-template-columns:minmax(0,1fr) 68px;gap:10px;margin-top:0}
.hero{position:relative;height:214px}
.halo{position:absolute;left:50%;top:100px;width:270px;height:270px;margin:-135px 0 0 -135px;background:radial-gradient(circle,rgba($rgb,.20),transparent 62%);animation:halo 6s ease-in-out infinite;pointer-events:none}
.sw{position:absolute;inset:-10px -24px;pointer-events:none;will-change:transform,opacity}
.sw svg{width:100%;height:100%;display:block;overflow:visible}
.sw1{filter:blur(4px);animation:d1 13s ease-in-out infinite alternate}
.sw2{filter:blur(3px);animation:d2 17s ease-in-out infinite alternate}
.sw3{filter:blur(1px);animation:d3 11s ease-in-out infinite alternate}
.stars i{position:absolute;width:2px;height:2px;border-radius:50%;background:rgba($rgb,.9);animation:tw 3.4s ease-in-out infinite}
.orbw{position:absolute;left:50%;top:38px;width:124px;height:124px;margin-left:-62px;animation:float 6s ease-in-out infinite;will-change:transform}
.orbb{position:absolute;inset:0;touch-action:manipulation}
.orbb.bump{animation:bump .7s cubic-bezier(.2,.9,.3,1.3)}
.orbit{position:absolute;left:50%;top:50%;width:230px;height:96px;margin:-48px 0 0 -115px;transform:rotate(-24deg);pointer-events:none}
.orbit svg{position:absolute;inset:0;width:100%;height:100%;overflow:visible}
.ob{z-index:1;clip-path:inset(0 0 50% 0)}
.of{z-index:3;clip-path:inset(50% 0 0 0)}
.dot{position:absolute;left:0;top:0;width:6px;height:6px;margin:-3px 0 0 -3px;border-radius:50%;background:rgb($rgb);box-shadow:0 0 10px 2px rgba($rgb,.8);z-index:4;display:none}
@supports (offset-path:path('M0 0')){.dot{display:block;offset-path:path('M223 48A108 28 0 1 1 7 48A108 28 0 1 1 223 48');offset-rotate:0deg;animation:trav 9s linear infinite}}
.orb{position:absolute;inset:0;z-index:2;border-radius:50%;border:1px solid rgba($w,.24);background:radial-gradient(circle at 30% 24%,rgba($w,.30),rgba($w,.07) 36%,rgba($shd,.40) 72%),radial-gradient(circle at 72% 84%,rgba($rgb,.24),transparent 56%);box-shadow:inset 0 0 24px rgba($w,.16),inset 0 2px 1px rgba($w,.5),inset 0 -12px 26px rgba($rgb,.22),0 0 44px -8px rgba($rgb,.5),0 16px 30px -12px rgba(0,0,0,.6)}
.rim{position:absolute;inset:-1px;border-radius:50%;background:conic-gradient(from 0deg,rgba($rgb,0),rgba($rgb,.95) 10%,rgba($rgb,0) 28%,rgba($rgb,0) 58%,rgba($rgb,.55) 76%,rgba($rgb,0));-webkit-mask:radial-gradient(farthest-side,transparent calc(100% - 3px),#000 calc(100% - 2px));mask:radial-gradient(farthest-side,transparent calc(100% - 3px),#000 calc(100% - 2px));animation:spin 12s linear infinite;will-change:transform}
.hl{position:absolute;left:15%;top:9%;width:36%;height:22%;border-radius:50%;background:linear-gradient(rgba($w,.6),rgba($w,0));transform:rotate(-28deg);animation:glint 7s ease-in-out infinite}
.ring{position:absolute;left:50%;top:50%;width:54px;height:54px;margin:-27px 0 0 -27px;border-radius:50%;border:9px solid rgba($rgb,.92);box-shadow:0 0 20px rgba($rgb,.65),inset 0 0 10px rgba($rgb,.5);animation:rpulse 4.2s ease-in-out infinite}
.wave{position:absolute;inset:0;z-index:5;border-radius:50%;border:2px solid rgba($rgb,.7);opacity:0;pointer-events:none}
.orbb.bump .wave{animation:wave .9s ease-out}
.refl{position:absolute;left:50%;top:166px;width:112px;height:34px;margin-left:-56px;border-radius:50%;background:radial-gradient(ellipse,rgba($rgb,.38),rgba($rgb,0) 70%);animation:reflect 6s ease-in-out infinite;pointer-events:none}
.srch{position:relative;margin-top:10px;height:46px}
.srch>svg{position:absolute;left:14px;top:13px;width:20px;height:20px;stroke:$mu;fill:none;stroke-width:1.8;stroke-linecap:round;pointer-events:none}
.srch input{height:46px;padding:0 44px 0 40px;font-size:13.5px;text-overflow:ellipsis;background:linear-gradient(100deg,transparent 38%,rgba($w,.22) 50%,transparent 62%) no-repeat,$glassBg;background-size:260% 100%,100% 100%;background-position:130% 0,0 0;animation:glaze 7s ease-in-out infinite;-webkit-backdrop-filter:blur(14px) saturate(1.5);backdrop-filter:blur(14px) saturate(1.5);box-shadow:inset 0 1px 0 rgba($w,.4),inset 0 -10px 18px rgba($shd,.2),0 12px 26px -10px rgba(0,0,0,.7)}
.srch input:focus{animation:none;border-color:$ac;box-shadow:0 0 0 1px $ac,0 0 28px -4px rgba($rgb,.45)}
@keyframes glaze{0%,55%{background-position:130% 0,0 0}100%{background-position:-70% 0,0 0}}
.mic{position:absolute;right:5px;top:5px;width:36px;height:36px;border-radius:50%;display:grid;place-items:center;color:$tx}
.mic svg{width:20px;height:20px;stroke:currentColor;fill:none;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
.side{display:flex;flex-direction:column;justify-content:space-around;align-items:center;padding:8px 3px;border-radius:28px}
.si{display:flex;flex-direction:column;align-items:center;gap:4px;width:100%;padding:16px 0;margin:-13px 0;font-size:10px;color:$tx;border-radius:18px}
.si i{width:40px;height:40px;border-radius:50%;display:grid;place-items:center;border:1px solid $bd;background:$ibg;box-shadow:$bsh}
.si.on i{color:$ac;border-color:rgba($rgb,.55);box-shadow:$bsh,0 0 16px -3px rgba($rgb,.6)}
.vd{display:flex;align-items:center;gap:14px;margin-top:14px;padding:13px 16px;border-radius:28px;color:$tx}
.vd:before{content:'';position:absolute;top:0;bottom:0;left:0;width:36%;background:linear-gradient(100deg,transparent,rgba($w,.10),transparent);transform:translateX(-150%) skewX(-18deg);animation:sheen 7s ease-in-out infinite;pointer-events:none}
.pl{position:relative;flex:none;width:58px;height:58px;border-radius:50%;display:grid;place-items:center;background:radial-gradient(circle at 34% 28%,rgba($rgb,1),rgba($rgb,.6));color:$bg;box-shadow:0 0 26px -2px rgba($rgb,.55),inset 0 1px 1px rgba(255,255,255,.6)}
.pl svg{width:24px;height:24px;margin-left:2px}
.pl:after{content:'';position:absolute;inset:-2px;border-radius:50%;border:1px solid rgba($rgb,.6);animation:ping 2.6s ease-out infinite}
.vd b{display:block;font-size:17px;font-weight:600}
.vd small{display:block;margin-top:4px;color:$mu;font-size:13.5px}
.vd>svg{margin-left:auto;flex:none;width:22px;height:22px;stroke:$mu;fill:none;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
.qs{display:grid;grid-template-columns:repeat(3,1fr);gap:12px 4px;margin-top:12px;padding:12px 6px;border-radius:24px}
.q{overflow:visible;display:flex;flex-direction:column;align-items:center;gap:6px;padding:18px 0;margin:-16px 0;font-size:11px;text-align:center;border-radius:16px}
.q i{width:40px;height:40px;border-radius:50%;display:grid;place-items:center;font-style:normal;font-weight:650;font-size:17px;color:$ac;border:1px solid $bd;background:radial-gradient(circle at 32% 26%,rgba($w,.16),rgba($w,.03) 70%),$ibg;box-shadow:$bsh,0 0 16px -2px rgba($rgb,.45);overflow:hidden}
.q i img{width:100%;height:100%;border-radius:50%;object-fit:cover;transform:scale(1.16);display:block}
.q i.ok{font-size:0}
.q i.yt{background:#f00;border-color:rgba(255,255,255,.25)}
.q i.yt svg{width:100%;height:100%;display:block}
.q{-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}
.mn{display:none;position:absolute;top:8px;left:calc(50% + 4px);width:26px;height:26px;z-index:5}
.mn:before{content:'';position:absolute;inset:4px;border-radius:50%;background:#ff3b30;box-shadow:0 1px 5px rgba(0,0,0,.55)}
.mn:after{content:'';position:absolute;left:9px;top:12px;width:8px;height:2px;border-radius:1px;background:#fff}
body.edit .q:not(.qp) .mn{display:block}
.qp i svg{width:20px;height:20px;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round}
.bgfx{position:fixed;left:0;right:0;top:0;height:var(--H,100vh);z-index:-1;pointer-events:none;overflow:hidden}
.bgfx b{position:absolute;pointer-events:none}
.bgfx .ga{left:-15%;bottom:-8%;width:130%;height:48%;background:radial-gradient(closest-side,rgba($rgb,.17),rgba($rgb,.06) 55%,rgba($rgb,0));animation:ga 15s ease-in-out infinite alternate}
.bgfx .gb{right:-30%;top:46%;width:90%;height:30%;background:radial-gradient(closest-side,rgba($rgb,.12),rgba($rgb,0));animation:gb 19s ease-in-out infinite alternate}
.lo{position:absolute;left:0;right:0;bottom:0;height:54%}
@keyframes ga{from{transform:translate(-4%,3%) scale(.96);opacity:.6}to{transform:translate(6%,-6%) scale(1.06);opacity:1}}
@keyframes gb{from{transform:translate(0,0) scale(1.04);opacity:.9}to{transform:translate(-8%,6%) scale(.9);opacity:.5}}
.rp{position:absolute;border-radius:50%;background:radial-gradient(circle,rgba($rgb,.38),rgba($rgb,0) 70%);transform:scale(0);animation:rp .65s ease-out forwards;pointer-events:none}
.hd,.hero,.srch,.side,.vd,.qs{animation:up .55s cubic-bezier(.2,.7,.2,1) backwards}
.hero{animation-delay:.05s}.srch{animation-delay:.1s}.side{animation-delay:.12s}.vd{animation-delay:.18s}.qs{animation-delay:.24s}
@keyframes float{0%,100%{transform:translateY(0)}50%{transform:translateY(-8px)}}
@keyframes bump{0%{transform:scale(1)}28%{transform:scale(.9)}62%{transform:scale(1.07)}100%{transform:scale(1)}}
@keyframes wave{0%{transform:scale(1);opacity:.8}100%{transform:scale(2.1);opacity:0}}
@keyframes reflect{0%,100%{transform:scale(1);opacity:.55}50%{transform:scale(.86,.9);opacity:.3}}
@keyframes spin{to{transform:rotate(360deg)}}
@keyframes rpulse{0%,100%{transform:scale(1)}50%{transform:scale(1.08)}}
@keyframes glint{0%,100%{transform:rotate(-28deg) translate(0,0);opacity:.9}50%{transform:rotate(-28deg) translate(5px,3px);opacity:.55}}
@keyframes halo{0%,100%{opacity:.55;transform:scale(.94)}50%{opacity:1;transform:scale(1.06)}}
@keyframes tw{0%,100%{opacity:.15}50%{opacity:1}}
@keyframes d1{from{transform:translate(8px,-4px) rotate(1.5deg);opacity:.55}to{transform:translate(-12px,10px) rotate(-2.5deg) scale(1.05);opacity:1}}
@keyframes d2{from{transform:translate(-10px,6px) rotate(-1deg);opacity:.9}to{transform:translate(12px,-8px) rotate(2deg) scale(1.04);opacity:.45}}
@keyframes d3{from{transform:translate(0,8px);opacity:.3}to{transform:translate(-8px,-10px);opacity:.85}}
@keyframes trav{0%{offset-distance:0%;opacity:1}49%{opacity:1}50%{offset-distance:50%;opacity:.3}100%{offset-distance:100%;opacity:.3}}
@keyframes ping{0%{transform:scale(1);opacity:.7}100%{transform:scale(1.55);opacity:0}}
@keyframes sheen{0%,62%{transform:translateX(-150%) skewX(-18deg)}100%{transform:translateX(420%) skewX(-18deg)}}
@keyframes rp{to{transform:scale(1);opacity:0}}
"""
    }

    private fun startBody(): String {
        val rgb = Color.red(accent).toString() + "," + Color.green(accent) + "," + Color.blue(accent)
        return """
<div class='bgfx'><b class='ga'></b><b class='gb'></b><div class='lo'><div class='sw sw1'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g3' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-20 255C70 180 190 215 380 125' fill='none' stroke='url(#g3)' stroke-width='12' stroke-linecap='round'/></svg></div>
<div class='sw sw2'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g4' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-20 325C100 265 240 305 380 230' fill='none' stroke='url(#g4)' stroke-width='7' stroke-linecap='round'/></svg></div>
<div class='sw sw3'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g5' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-10 140C90 100 230 130 380 55' fill='none' stroke='url(#g5)' stroke-width='3' stroke-linecap='round'/></svg></div></div><div class='stars'><i style='left:12%;top:58%'></i><i style='left:78%;top:64%;animation-delay:.7s'></i><i style='left:40%;top:72%;animation-delay:1.5s'></i><i style='left:90%;top:80%;animation-delay:2.1s'></i><i style='left:8%;top:86%;animation-delay:.3s'></i><i style='left:62%;top:92%;animation-delay:1.1s'></i><i style='left:28%;top:96%;animation-delay:2.6s'></i><i style='left:84%;top:48%;animation-delay:1.8s'></i></div></div>
<div class='hd'><div class='bm'>${BRAND_SVG}<div class='tg'>Browse. Discover. Play.</div></div></div>
<div class='main'><div>
<div class='hero'><div class='halo'></div>
<div class='sw sw1'><svg viewBox='0 0 280 230' preserveAspectRatio='none'><defs><linearGradient id='g1' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='280' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-10 170C50 90 130 60 290 20' fill='none' stroke='url(#g1)' stroke-width='12' stroke-linecap='round'/></svg></div>
<div class='sw sw2'><svg viewBox='0 0 280 230' preserveAspectRatio='none'><path d='M-10 60C70 150 170 190 290 150' fill='none' stroke='url(#g1)' stroke-width='7' stroke-linecap='round'/></svg></div>
<div class='sw sw3'><svg viewBox='0 0 280 230' preserveAspectRatio='none'><path d='M20 225C60 150 170 130 290 90' fill='none' stroke='url(#g1)' stroke-width='3' stroke-linecap='round'/></svg></div>
<div class='stars'><i style='left:8%;top:14%'></i><i style='left:30%;top:6%;animation-delay:.8s'></i><i style='left:86%;top:20%;animation-delay:1.6s'></i><i style='left:92%;top:58%;animation-delay:.4s'></i><i style='left:5%;top:62%;animation-delay:2.2s'></i><i style='left:22%;top:88%;animation-delay:1.1s'></i><i style='left:74%;top:84%;animation-delay:2.6s'></i><i style='left:60%;top:4%;animation-delay:1.9s'></i></div>
<div class='orbw'><div class='orbb'>
<div class='orbit ob'><svg viewBox='0 0 230 96'><defs><linearGradient id='g2' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='230' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='.05'/><stop offset='.7' stop-color='rgb($rgb)' stop-opacity='.55'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='.95'/></linearGradient></defs><ellipse cx='115' cy='48' rx='108' ry='28' fill='none' stroke='url(#g2)' stroke-width='1.6'/></svg></div>
<div class='orb'><div class='rim'></div><div class='hl'></div><div class='ring'></div></div>
<div class='orbit of'><svg viewBox='0 0 230 96'><ellipse cx='115' cy='48' rx='108' ry='28' fill='none' stroke='url(#g2)' stroke-width='1.6'/></svg></div>
<div class='orbit' style='z-index:4'><i class='dot'></i></div>
<div class='wave'></div></div></div>
<div class='refl'></div></div>
<form class='srch' action='https://onair.search/' method='get'><svg viewBox='0 0 24 24'><circle cx='11' cy='11' r='6.5'/><path d='M16 16l4.5 4.5'/></svg><input name='q' type='search' autocomplete='off' placeholder='${enc(t("ssph"))}'><a class='mic fx' href='https://onair.start/do/voice' aria-label='${enc(t("voice"))}'><svg viewBox='0 0 24 24'><rect x='9' y='3' width='6' height='11' rx='3'/><path d='M5.5 11.5a6.5 6.5 0 0013 0M12 18v3'/></svg></a></form>
</div>
<nav class='side gl'>
<a class='si fx' href='https://onair.start/do/undercover'><i><svg viewBox='0 0 24 24'><path d='M3.5 11h17'/><path d='M6.6 11l1.3-5.5h8.2l1.3 5.5'/><circle cx='8' cy='16' r='2.7'/><circle cx='16' cy='16' r='2.7'/><path d='M10.7 16h2.6'/></svg></i><span>${enc(t("uc"))}</span></a>
<a class='si fx' href='https://onair.start/do/speed'><i><svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='2.6'/><ellipse cx='12' cy='12' rx='9' ry='3.6' transform='rotate(-24 12 12)'/><circle cx='12' cy='12' r='8.2' stroke-opacity='.4'/></svg></i><span style='white-space:nowrap'>${enc(t("speed"))}</span></a>
<a class='si fx' href='https://onair.start/do/settings'><i><svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='3'/><path d='M19.4 15a1.65 1.65 0 00.33 1.82l.06.06a2 2 0 01-2.83 2.83l-.06-.06a1.65 1.65 0 00-1.82-.33 1.65 1.65 0 00-1 1.51V21a2 2 0 01-4 0v-.09A1.65 1.65 0 009 19.4a1.65 1.65 0 00-1.82.33l-.06.06a2 2 0 01-2.83-2.83l.06-.06a1.65 1.65 0 00.33-1.82 1.65 1.65 0 00-1.51-1H3a2 2 0 010-4h.09A1.65 1.65 0 004.6 9a1.65 1.65 0 00-.33-1.82l-.06-.06a2 2 0 012.83-2.83l.06.06a1.65 1.65 0 001.82.33H9a1.65 1.65 0 001-1.51V3a2 2 0 014 0v.09a1.65 1.65 0 001 1.51 1.65 1.65 0 001.82-.33l.06-.06a2 2 0 012.83 2.83l-.06.06a1.65 1.65 0 00-.33 1.82V9a1.65 1.65 0 001.51 1H21a2 2 0 010 4h-.09a1.65 1.65 0 00-1.51 1z'/></svg></i><span>${enc(t("settings"))}</span></a>
</nav></div>
<div class='qs gl'>
${quickSitesHtml()}
<a class='q qp fx' href='https://onair.start/do/addsite' aria-label='${enc(t("addsite"))}'><i><svg viewBox='0 0 24 24'><path d='M12 5v14M5 12h14'/></svg></i><span>&nbsp;</span></a>
</div>
"""
    }

    private fun startHtml(): String =
        pageHead(startCss()) + startBody() + "<script>" + START_JS + "</script><script>" + START_EDIT_JS + "</script></body></html>"


    // ------------------------------------------------------------ smart search page (onair.search)

    /** "I wanna see from" settings, saved as {"on":true,"only":false,"list":["a.com"]}. */
    private fun mySitesApply() {
        try {
            val o = JSONObject(prefs.getString("mysites", "") ?: "")
            val arr = o.optJSONArray("list")
            val list = ArrayList<String>()
            if (arr != null) for (i in 0 until arr.length()) list.add(arr.optString(i))
            SmartSearch.mySites = if (o.optBoolean("on", false)) list else emptyList()
            SmartSearch.myOnly = o.optBoolean("only", false)
        } catch (_: Throwable) {
            SmartSearch.mySites = emptyList()
            SmartSearch.myOnly = false
        }
    }

    private fun mySitesSave(raw: String): String {
        return try {
            val o = JSONObject(raw)
            val dom = Regex("^([a-z0-9\\u00a1-\\uffff]([a-z0-9\\u00a1-\\uffff-]*[a-z0-9\\u00a1-\\uffff])?\\.)+[a-z\\u00a1-\\uffff]{2,}$")
            val arr = o.optJSONArray("list")
            val list = JSONArray()
            val seen = HashSet<String>()
            if (arr != null) for (i in 0 until arr.length()) {
                val d = arr.optString(i).trim().lowercase()
                if (dom.matches(d) && seen.add(d) && list.length() < 100) list.put(d)
            }
            val out = JSONObject().put("on", o.optBoolean("on", false)).put("only", o.optBoolean("only", false)).put("list", list)
            prefs.edit().putString("mysites", out.toString()).apply()
            "{\"ok\":1}"
        } catch (_: Throwable) { "{\"ok\":0}" }
    }

    private fun searchResponse(uri: Uri): WebResourceResponse {
        val path = uri.path ?: ""
        val q = (uri.getQueryParameter("q") ?: "").trim()
        return if (path == "/api") {
            SmartSearch.appCtx = ctx.applicationContext
            SmartSearch.hostView = this
            val page = (uri.getQueryParameter("p") ?: "1").toIntOrNull()?.coerceIn(1, 10) ?: 1
            val set = uri.getQueryParameter("set") ?: "fast"
            val type = uri.getQueryParameter("type") ?: ""
            val op = uri.getQueryParameter("op") ?: ""
            if (op != "setsites") mySitesApply()
            val body = if (op == "setsites") {
                mySitesSave(uri.getQueryParameter("v") ?: "")
            } else if (type == "mine") {
                if (q.isEmpty()) "{\"items\":[]}" else SmartSearch.mine(q, page)
            } else if (type == "images" || type == "videos") {
                if (q.isEmpty()) "{\"items\":[]}" else SmartSearch.media(q, type, page)
            } else if (q.isEmpty()) "{\"engines\":[],\"common\":[],\"single\":[]}" else SmartSearch.run(q, page, set)
            WebResourceResponse(
                "application/json", "utf-8", 200, "OK",
                mapOf("Access-Control-Allow-Origin" to "*", "Cache-Control" to "no-store"),
                ByteArrayInputStream(body.toByteArray(Charsets.UTF_8))
            )
        } else if (path.isEmpty() || path == "/") {
            WebResourceResponse("text/html", "utf-8", ByteArrayInputStream(searchHtml(q, uri.getQueryParameter("t") ?: "all").toByteArray(Charsets.UTF_8)))
        } else {
            WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        }
    }

    private fun searchCss(): String {
        val tx = hex(textCol())
        val mu = hex(subCol())
        val ac = hex(accent)
        val rgb = Color.red(accent).toString() + "," + Color.green(accent) + "," + Color.blue(accent)
        val bd = if (light) "rgba(0,0,0,.12)" else "rgba(255,255,255,.13)"
        val glassBg = if (light) "linear-gradient(150deg,rgba(255,255,255,.9),rgba(255,255,255,.5) 60%)"
        else "linear-gradient(150deg,rgba(255,255,255,.12),rgba(255,255,255,.03) 60%)"
        val sh = if (light) "inset 0 1px 0 #fff,inset 0 -8px 16px rgba(0,0,0,.04),0 10px 24px -12px rgba(0,0,0,.3)"
        else "inset 0 1px 0 rgba(255,255,255,.28),inset 0 -8px 16px rgba(0,0,0,.25),0 10px 24px -8px rgba(0,0,0,.8)"
        val ibg = if (light) "rgba(0,0,0,.05)" else "rgba(255,255,255,.07)"
        val ivbg = if (light) "rgba(242,240,235,.94)" else "rgba(8,8,8,.94)"
        return """
body{padding:0 16px 100px;background:transparent;overflow-x:hidden}
.slogo{display:block;height:30px;width:auto;margin:2px 0 14px 4px;pointer-events:none;-webkit-user-select:none;user-select:none}
.slogo.lt{filter:invert(1)}
.s{margin:0 0 12px}
.s input{height:48px}
.eng{display:flex;gap:6px;overflow-x:auto;margin:0 0 4px;padding:2px 0 4px;scrollbar-width:none}
.eng::-webkit-scrollbar{display:none}
.chip{flex:none;font-size:11px;padding:5px 10px;border-radius:14px;border:1px solid $bd;background:$ibg;color:$tx;white-space:nowrap}
.bad{margin:2px 4px 16px;font-size:10.5px;color:$mu;line-height:1.5}
.vb{display:inline-block;margin:4px 6px 8px 0;padding:6px 12px;border-radius:14px;background:rgba(127,127,127,.2);font-size:11.5px;color:$mu}
.lab{margin:16px 4px 10px;font-size:11px;letter-spacing:.07em;color:$mu;font-weight:600;text-transform:uppercase}
.card{display:block;padding:12px 14px 14px;border-radius:20px;margin:0 0 11px;border:1px solid $bd;background:$glassBg;box-shadow:$sh;color:$tx;text-decoration:none;transition:transform .15s,box-shadow .2s;animation:up .45s cubic-bezier(.2,.7,.2,1) backwards}
.card:active{transform:scale(.985);box-shadow:inset 0 3px 8px rgba(0,0,0,.3),0 0 22px -4px rgba($rgb,.4)}
.top{display:flex;align-items:flex-start;gap:10px;margin-bottom:8px}
.lgw{flex:none;width:36px;height:36px;border-radius:50%;border:1px solid $bd;background:$ibg;display:grid;place-items:center;overflow:hidden;font-weight:650;font-size:15px;color:$ac}
.lgw img{width:100%;height:100%;border-radius:0;object-fit:cover;display:block}
.lgw.ok span{display:none}
.who{min-width:0;flex:1;padding-top:1px}
.nm{font-size:13.5px;font-weight:600;color:$tx;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.ur{margin-top:1px;font-size:11.5px;color:$mu;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.bd{flex:none;display:flex;flex-wrap:wrap;gap:4px;justify-content:flex-end;max-width:42%}
.bd b{font-size:9.5px;font-weight:600;letter-spacing:.03em;padding:3px 7px;border-radius:9px;border:1px solid rgba($rgb,.4);background:rgba($rgb,.12);color:$ac;white-space:nowrap}
.tt{font-size:16px;font-weight:600;line-height:1.3;margin:0 0 5px;letter-spacing:-.01em;word-break:break-word}
.sn{font-size:13px;line-height:1.5;color:$mu;display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden;word-break:break-word}
.sk{height:104px;border-radius:20px;margin:0 0 11px;border:1px solid $bd;background:$glassBg;animation:shim 1.4s ease-in-out infinite}
.msg{padding:22px 8px;text-align:center;color:$mu;font-size:13.5px;line-height:1.6}
.more{display:block;width:100%;height:50px;margin:6px 0 0;border-radius:25px;border:1px solid $bd;background:$glassBg;box-shadow:$sh;color:$tx;font:inherit;font-size:15px;font-weight:600;transition:transform .15s,opacity .2s}
.more:active{transform:scale(.97)}
.more:disabled{opacity:.6}
.tabs{display:flex;gap:8px;margin:0 0 8px;padding:2px 0 8px;overflow-x:auto;scrollbar-width:none}
.tabs::-webkit-scrollbar{display:none}
.tab{flex:none;display:flex;align-items:center;gap:7px;height:38px;padding:0 16px 0 13px;border-radius:19px;border:1px solid $bd;background:$ibg;color:$mu;font:inherit;font-size:14px;font-weight:600;-webkit-appearance:none;appearance:none;transition:transform .15s,color .2s,background .2s,box-shadow .2s,border-color .2s}
.tab svg{width:17px;height:17px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
.tab:active{transform:scale(.95)}
.tab.on{color:$tx;border-color:rgba($rgb,.55);background:linear-gradient(150deg,rgba($rgb,.28),rgba($rgb,.1));box-shadow:$sh,0 0 20px -6px rgba($rgb,.7)}
.tab.on svg{stroke:$ac}
.fx{position:relative;overflow:hidden}
.rp{position:absolute;border-radius:50%;background:radial-gradient(circle,rgba($rgb,.38),rgba($rgb,0) 70%);transform:scale(0);animation:rp .65s ease-out forwards;pointer-events:none}
@keyframes rp{to{transform:scale(1);opacity:0}}
.iv{position:fixed;left:0;right:0;top:0;bottom:0;z-index:60;overflow-y:auto;overflow-x:hidden;-webkit-overflow-scrolling:touch;overscroll-behavior:contain;background:$ivbg;-webkit-backdrop-filter:blur(22px);backdrop-filter:blur(22px);opacity:0;transform:translateY(14px) scale(.985);transition:opacity .22s,transform .22s}
.iv.on{opacity:1;transform:none}
.iv .ib{position:sticky;top:0;z-index:3;display:flex;align-items:center;gap:10px;padding:50px 14px 8px;background:$ivbg}
.iv .ix{flex:none;width:40px;height:40px;border-radius:50%;border:1px solid $bd;background:$ibg;color:$tx;display:grid;place-items:center;box-shadow:$sh;-webkit-appearance:none;appearance:none;transition:transform .15s}
.iv .ix:active{transform:scale(.92)}
.iv .ix svg{width:18px;height:18px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round}
.iv .isite{min-width:0;flex:1;font-size:13.5px;font-weight:600;color:$tx;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.iv .ivb{margin:6px 14px 0;border-radius:20px;overflow:hidden;border:1px solid $bd;background:$ibg;box-shadow:$sh;display:block;min-height:180px}
.iv .ivb img{display:block;width:100%;height:auto;max-height:72vh;object-fit:contain}
.iv .ivb img.lo{filter:blur(6px);transform:scale(1.02)}
.iv .itt{margin:12px 18px 0;font-size:15px;font-weight:600;line-height:1.35;color:$tx;word-break:break-word}
.iv .isub{margin:3px 18px 0;font-size:12px;color:$mu;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.iv .go{display:flex;align-items:center;justify-content:center;gap:8px;height:46px;margin:12px 14px 0;border-radius:23px;border:1px solid rgba($rgb,.55);background:linear-gradient(150deg,rgba($rgb,.28),rgba($rgb,.1));box-shadow:$sh;color:$tx;font-size:14.5px;font-weight:600;text-decoration:none;transition:transform .15s}
.iv .go:active{transform:scale(.97)}
.iv .rl{padding:6px 14px 100px}
.iv .rl .lab{margin:20px 4px 12px}
.wsb{display:flex;align-items:center;gap:8px;height:36px;margin:0 0 10px;padding:0 14px 0 11px;border-radius:18px;border:1px solid $bd;background:$ibg;color:$tx;font:inherit;font-size:13px;font-weight:600;-webkit-appearance:none;appearance:none;transition:transform .15s,border-color .2s,box-shadow .2s,background .2s}
.wsb:active{transform:scale(.96)}
.wsb svg{width:16px;height:16px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
.wsb.on{border-color:rgba($rgb,.55);background:linear-gradient(150deg,rgba($rgb,.26),rgba($rgb,.08));box-shadow:0 0 18px -6px rgba($rgb,.7)}
.wsb.on svg{stroke:$ac}
.wsb em{font-style:normal;font-size:11px;color:$mu;font-weight:600}
.wso{position:fixed;left:0;right:0;top:0;bottom:0;z-index:70;display:flex;align-items:flex-end;background:rgba(0,0,0,.5);-webkit-backdrop-filter:blur(6px);backdrop-filter:blur(6px);opacity:0;transition:opacity .22s}
.wso.on{opacity:1}
.wsp{width:100%;max-height:88%;overflow-y:auto;overscroll-behavior:contain;border-radius:28px 28px 0 0;border:1px solid $bd;border-bottom:0;background:$ivbg;box-shadow:$sh;padding:10px 18px 28px;transform:translateY(46px);transition:transform .3s cubic-bezier(.2,.8,.2,1)}
.wso.on .wsp{transform:none}
.wsh{width:42px;height:5px;border-radius:3px;margin:0 auto 14px;background:$bd}
.wst{font-size:19px;font-weight:650;color:$tx;margin:0 2px 4px}
.wss{font-size:12.5px;line-height:1.5;color:$mu;margin:0 2px 14px}
.wsr{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 14px;border-radius:20px;border:1px solid $bd;background:$glassBg;box-shadow:$sh;margin:0 0 10px;color:$tx;font-size:14.5px;font-weight:600}
.wtg{flex:none;position:relative;width:52px;height:30px;border-radius:15px;border:1px solid $bd;background:$ibg;-webkit-appearance:none;appearance:none;padding:0;transition:background .2s,border-color .2s}
.wtg i{position:absolute;left:3px;top:3px;width:22px;height:22px;border-radius:50%;background:$mu;box-shadow:0 2px 6px rgba(0,0,0,.4);transition:transform .24s cubic-bezier(.3,1.4,.5,1),background .2s}
.wtg.on{background:rgba($rgb,.38);border-color:rgba($rgb,.65)}
.wtg.on i{transform:translateX(22px);background:$ac}
.wsg{display:flex;gap:6px;padding:4px;border-radius:22px;border:1px solid $bd;background:$ibg;margin:0 0 14px}
.wsg button{flex:1;height:38px;border-radius:18px;border:0;background:transparent;color:$mu;font:inherit;font-size:13px;font-weight:600;-webkit-appearance:none;appearance:none;transition:background .2s,color .2s,box-shadow .2s}
.wsg button.on{color:$tx;background:linear-gradient(150deg,rgba($rgb,.3),rgba($rgb,.1));box-shadow:$sh}
.wsa{display:flex;gap:8px}
.wsa input{flex:1;min-width:0;width:auto;height:48px;padding:0 18px;border-radius:24px}
.wpl{flex:none;width:48px;height:48px;border-radius:50%;border:1px solid rgba($rgb,.55);background:linear-gradient(150deg,rgba($rgb,.3),rgba($rgb,.1));box-shadow:$sh;color:$tx;display:grid;place-items:center;-webkit-appearance:none;appearance:none;padding:0;transition:transform .15s}
.wpl:active{transform:scale(.92)}
.wpl svg,.wx svg{width:20px;height:20px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round}
.wer{min-height:18px;margin:4px 6px 6px;font-size:12px;color:#ff8a8a}
.wsl{margin:0 0 6px}
.wi{display:flex;align-items:center;gap:10px;padding:8px 8px 8px 8px;border-radius:18px;border:1px solid $bd;background:$ibg;margin:0 0 8px;animation:up .3s cubic-bezier(.2,.7,.2,1) backwards}
.wi .lgw{width:32px;height:32px;font-size:14px}
.wi .nm{flex:1;min-width:0}
.wx{flex:none;width:34px;height:34px;border-radius:50%;border:0;background:transparent;color:$mu;display:grid;place-items:center;-webkit-appearance:none;appearance:none;padding:0}
.wx svg{width:16px;height:16px}
.wx:active{background:$ibg}
.wsave{display:block;width:100%;height:52px;margin-top:8px;border-radius:26px;border:1px solid rgba($rgb,.55);background:linear-gradient(150deg,rgba($rgb,.32),rgba($rgb,.1));box-shadow:$sh,0 0 22px -6px rgba($rgb,.7);color:$tx;font:inherit;font-size:15.5px;font-weight:650;-webkit-appearance:none;appearance:none;transition:transform .15s,opacity .2s}
.wsave:active{transform:scale(.97)}
.wsave:disabled{opacity:.6}
.mg{display:flex;gap:10px;align-items:flex-start}
.mc{flex:1;min-width:0;display:flex;flex-direction:column;gap:12px}
.im{display:block;color:$tx;text-decoration:none;animation:up .4s cubic-bezier(.2,.7,.2,1) backwards}
.im .ph{position:relative;aspect-ratio:1;border-radius:18px;overflow:hidden;border:1px solid $bd;background:$ibg;box-shadow:$sh;transition:transform .15s}
.im:active .ph{transform:scale(.97)}
.im img{display:block;width:100%;height:100%;object-fit:cover}
.im .it{margin:6px 4px 0;font-size:12px;line-height:1.35;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;word-break:break-word}
.im .is{margin:2px 4px 0;font-size:11px;color:$mu;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.vc{display:block;margin:0 0 16px;color:$tx;text-decoration:none;animation:up .4s cubic-bezier(.2,.7,.2,1) backwards}
.vc .th{position:relative;aspect-ratio:16/9;border-radius:20px;overflow:hidden;border:1px solid $bd;background:$ibg;box-shadow:$sh;transition:transform .15s}
.vc:active .th{transform:scale(.985)}
.vc .th img{display:block;width:100%;height:100%;object-fit:cover}
.vc .du{position:absolute;right:8px;bottom:8px;padding:3px 8px;border-radius:10px;font-size:11.5px;font-weight:600;color:#fff;background:rgba(0,0,0,.62);-webkit-backdrop-filter:blur(8px);backdrop-filter:blur(8px)}
.vc .pl{position:absolute;left:50%;top:50%;width:46px;height:46px;margin:-23px 0 0 -23px;border-radius:50%;display:grid;place-items:center;background:rgba(0,0,0,.42);border:1px solid rgba(255,255,255,.35);-webkit-backdrop-filter:blur(8px);backdrop-filter:blur(8px)}
.vc .pl svg{width:20px;height:20px;fill:#fff;margin-left:2px}
.vc .vt{margin:9px 4px 4px;font-size:15.5px;font-weight:600;line-height:1.3;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;word-break:break-word}
.vc .vm{display:flex;align-items:center;gap:7px;margin:0 4px;font-size:12px;color:$mu}
.vc .vm .lgw{width:20px;height:20px;font-size:10px}
.vc .vm span{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
@keyframes shim{0%,100%{opacity:1}50%{opacity:.4}}
.sw{position:absolute;inset:-10px -24px;pointer-events:none;will-change:transform,opacity}
.sw svg{width:100%;height:100%;display:block;overflow:visible}
.sw1{filter:blur(4px);animation:d1 13s ease-in-out infinite alternate}
.sw2{filter:blur(3px);animation:d2 17s ease-in-out infinite alternate}
.sw3{filter:blur(1px);animation:d3 11s ease-in-out infinite alternate}
.stars i{position:absolute;width:2px;height:2px;border-radius:50%;background:rgba($rgb,.9);animation:tw 3.4s ease-in-out infinite}
.bgfx{position:fixed;left:0;right:0;top:0;height:var(--H,100vh);z-index:-1;pointer-events:none;overflow:hidden}
.bgfx b{position:absolute;pointer-events:none}
.bgfx .ga{left:-15%;bottom:-8%;width:130%;height:48%;background:radial-gradient(closest-side,rgba($rgb,.17),rgba($rgb,.06) 55%,rgba($rgb,0));animation:ga 15s ease-in-out infinite alternate}
.bgfx .gb{right:-30%;top:46%;width:90%;height:30%;background:radial-gradient(closest-side,rgba($rgb,.12),rgba($rgb,0));animation:gb 19s ease-in-out infinite alternate}
.lo{position:absolute;left:0;right:0;bottom:0;height:54%}
@keyframes ga{from{transform:translate(-4%,3%) scale(.96);opacity:.6}to{transform:translate(6%,-6%) scale(1.06);opacity:1}}
@keyframes gb{from{transform:translate(0,0) scale(1.04);opacity:.9}to{transform:translate(-8%,6%) scale(.9);opacity:.5}}
@keyframes tw{0%,100%{opacity:.15}50%{opacity:1}}
@keyframes d1{from{transform:translate(8px,-4px) rotate(1.5deg);opacity:.55}to{transform:translate(-12px,10px) rotate(-2.5deg) scale(1.05);opacity:1}}
@keyframes d2{from{transform:translate(-10px,6px) rotate(-1deg);opacity:.9}to{transform:translate(12px,-8px) rotate(2deg) scale(1.04);opacity:.45}}
@keyframes d3{from{transform:translate(0,8px);opacity:.3}to{transform:translate(-8px,-10px);opacity:.85}}
"""
    }

    /** The same moving background the home page and the tab switcher use (glows, waves, stars). */
    private fun bgfxHtml(): String {
        val rgb = Color.red(accent).toString() + "," + Color.green(accent) + "," + Color.blue(accent)
        return """<div class='bgfx'><b class='ga'></b><b class='gb'></b><div class='lo'><div class='sw sw1'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g3' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-20 255C70 180 190 215 380 125' fill='none' stroke='url(#g3)' stroke-width='12' stroke-linecap='round'/></svg></div>
<div class='sw sw2'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g4' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-20 325C100 265 240 305 380 230' fill='none' stroke='url(#g4)' stroke-width='7' stroke-linecap='round'/></svg></div>
<div class='sw sw3'><svg viewBox='0 0 360 350' preserveAspectRatio='none'><defs><linearGradient id='g5' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='360' y2='0'><stop offset='0' stop-color='rgb($rgb)' stop-opacity='0'/><stop offset='.55' stop-color='rgb($rgb)' stop-opacity='.5'/><stop offset='1' stop-color='rgb($rgb)' stop-opacity='0'/></linearGradient></defs><path d='M-10 140C90 100 230 130 380 55' fill='none' stroke='url(#g5)' stroke-width='3' stroke-linecap='round'/></svg></div></div><div class='stars'><i style='left:12%;top:58%'></i><i style='left:78%;top:64%;animation-delay:.7s'></i><i style='left:40%;top:72%;animation-delay:1.5s'></i><i style='left:90%;top:80%;animation-delay:2.1s'></i><i style='left:8%;top:86%;animation-delay:.3s'></i><i style='left:62%;top:92%;animation-delay:1.1s'></i><i style='left:28%;top:96%;animation-delay:2.6s'></i><i style='left:84%;top:48%;animation-delay:1.8s'></i></div></div>"""
    }

    private fun searchHtml(q: String, tab0: String = "all"): String {
        fun js(s: String): String = JSONObject.quote(s).replace("</", "<\\/")
        val qjs = js(q)
        val tab = if (tab0 == "images" || tab0 == "videos") tab0 else "all"
        val tabjs = js(tab)
        val myjs = js(prefs.getString("mysites", "") ?: "")
        val tr = "{none:" + js(t("ssnone")) + ",multi:" + js(t("ssmulti")) + ",one:" + js(t("ssone")) +
            ",more:" + js(t("ssmore")) + ",load:" + js(t("ssload")) + ",end:" + js(t("ssend")) +
            ",page:" + js(t("sspage")) + ",unav:" + js(t("ssunav")) + ",visit:" + js(t("ssvisit")) + ",rel:" + js(t("ssrel")) + ",close:" + js(t("ssclose")) + listOf("wfrom", "wsub", "won", "wfirst", "wonly", "wph", "wsave", "werr", "wdup", "wmax", "wempty", "wmine", "wsOn", "wsOff").joinToString("") { k -> "," + k + ":" + js(t(k)) } + "}"
        val sk = "<div class='sk'></div>".repeat(4)
        val script = """
(function(){
var Q=$qjs,T=$tr,TAB0=$tabjs,MYRAW=$myjs;
function el(t,c,x){var e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e}
function skel(n){var f=document.createDocumentFragment();for(var i=0;i<n;i++)f.appendChild(el('div','sk'));return f}
function site(h){h=h.replace(/^www\./,'');var p=h.split('.');
if(p.length>2&&p[p.length-1].length==2&&/^(co|com|org|net|gov|edu|ac)${'$'}/.test(p[p.length-2]))p=p.slice(0,-2);else p=p.slice(0,-1);
var n=p.length?p[p.length-1]:h;return n.charAt(0).toUpperCase()+n.slice(1)}
function crumbs(u){try{var x=new URL(u),s=x.pathname.split('/').filter(Boolean).slice(0,3).map(function(a){try{return decodeURIComponent(a)}catch(e){return a}});
return x.protocol+'//'+x.hostname+(s.length?' \u203a '+s.join(' \u203a '):'')}catch(e){return u}}
function host(u){try{return new URL(u).hostname}catch(e){return ''}}
var seq=0;
function card(r){var a=el('a','card');a.href=r.u;a.style.animationDelay=Math.min(seq++,8)*30+'ms';
var h=host(r.u),top=el('div','top'),lg=el('div','lgw'),sp=el('span',null,(site(h)||'?').charAt(0));lg.appendChild(sp);
var im=document.createElement('img');im.alt='';im.referrerPolicy='no-referrer';im.onload=function(){lg.className+=' ok'};im.onerror=function(){if(im.parentNode)im.parentNode.removeChild(im)};
im.src='https://www.google.com/s2/favicons?domain='+h+'&sz=128';lg.appendChild(im);top.appendChild(lg);
var w=el('div','who');w.appendChild(el('div','nm',site(h)));w.appendChild(el('div','ur',crumbs(r.u)));top.appendChild(w);
var b=el('div','bd');r.e.forEach(function(x){b.appendChild(el('b',null,x))});top.appendChild(b);a.appendChild(top);
a.appendChild(el('div','tt',r.t));if(r.s)a.appendChild(el('div','sn',r.s));return a}
var res=document.getElementById('res'),more=document.getElementById('more'),eng=document.getElementById('eng'),bad=document.getElementById('bad');
var data=[],boxes=[],counts=[],busy=false;
var MY={};try{MY=JSON.parse(MYRAW||'{}')||{}}catch(e){MY={}}
var myOn=!!(MY.on&&MY.list&&MY.list.length),myOnly=myOn&&!!MY.only;
var mineEl=document.getElementById('mine'),mineSeen={},minePages=0;
function loadMine(cb,before){var p=minePages;
if(p===0)mineEl.appendChild(skel(3));
fetch('https://onair.search/api?type=mine&q='+encodeURIComponent(Q)+'&p='+(p+1)).then(function(r){return r.json()}).then(function(d){return d.items||[]}).catch(function(){return []}).then(function(items){
if(p===0)mineEl.textContent='';
var fresh=items.filter(function(r){if(!r.k||mineSeen[r.k])return false;mineSeen[r.k]=1;return true});
if(p===0&&fresh.length)mineEl.appendChild(el('div','lab',T.wmine));
if(p===0&&!fresh.length&&myOnly)mineEl.appendChild(el('div','msg',T.none));
if(fresh.length){var b=el('div');fresh.forEach(function(r){b.appendChild(card(r))});if(before&&before.parentNode&&p>0)res.insertBefore(b,before);else mineEl.appendChild(b)}
minePages++;
if(p===0&&!myOnly&&fresh.length){for(var i=0;i<boxes.length;i++){if(data[i])draw(i,true)}}
if(cb)cb(fresh.length)})}
var wsb=document.getElementById('wsb'),wse=document.getElementById('wse');
(function(){var n=(MY.list||[]).length;wse.textContent=n?((MY.on?T.wsOn:T.wsOff)+' \u00b7 '+n):'';wsb.className='wsb fx'+(myOn?' on':'')})();
var WSO=null,wsPushed=false;
function plock(on){try{if(window.OnairBr&&OnairBr.pullLock)OnairBr.pullLock(on)}catch(e){}}
function wnorm(v){v=String(v||'').trim().toLowerCase().replace(/^[a-z][a-z0-9+.-]*:\/\//,'').replace(/^www\./,'');return v.split(/[\/?#:]/)[0]}
function wok(d){return /^([a-z0-9\u00a1-\uffff]([a-z0-9\u00a1-\uffff-]*[a-z0-9\u00a1-\uffff])?\.)+[a-z\u00a1-\uffff]{2,}${'$'}/.test(d)}
function closeWS(fromPop){if(!WSO)return;var v=WSO;WSO=null;plock(false);v.className='wso';setTimeout(function(){if(v.parentNode)v.parentNode.removeChild(v)},260);document.body.style.overflow='';
if(!fromPop&&wsPushed){wsPushed=false;try{history.back()}catch(e){}}wsPushed=false}
function openWS(){
if(WSO)return;
var d={on:!!MY.on,only:!!MY.only,list:(MY.list||[]).slice()};
var ov=el('div','wso'),sh=el('div','wsp');ov.appendChild(sh);WSO=ov;
sh.appendChild(el('div','wsh'));sh.appendChild(el('div','wst',T.wfrom));sh.appendChild(el('div','wss',T.wsub));
var r1=el('div','wsr');r1.appendChild(el('span',null,T.won));
var tg=el('button','wtg'+(d.on?' on':''));tg.type='button';tg.setAttribute('aria-label',T.won);tg.appendChild(document.createElement('i'));r1.appendChild(tg);sh.appendChild(r1);
tg.onclick=function(){d.on=!d.on;tg.className='wtg'+(d.on?' on':'')};
var sg=el('div','wsg'),b1=el('button',null,T.wfirst),b2=el('button',null,T.wonly);b1.type='button';b2.type='button';sg.appendChild(b1);sg.appendChild(b2);sh.appendChild(sg);
function seg(){b1.className=d.only?'':'on';b2.className=d.only?'on':''}seg();
b1.onclick=function(){d.only=false;seg()};b2.onclick=function(){d.only=true;seg()};
var ar=el('div','wsa'),inp=document.createElement('input');inp.type='text';inp.setAttribute('inputmode','url');inp.setAttribute('autocomplete','off');inp.setAttribute('autocapitalize','off');inp.placeholder=T.wph;
var pb=el('button','wpl');pb.type='button';pb.setAttribute('aria-label','+');pb.innerHTML="<svg viewBox='0 0 24 24'><path d='M12 5v14M5 12h14'/></svg>";
ar.appendChild(inp);ar.appendChild(pb);sh.appendChild(ar);
var er=el('div','wer');sh.appendChild(er);
var ls=el('div','wsl');sh.appendChild(ls);
var sv=el('button','wsave',T.wsave);sv.type='button';sh.appendChild(sv);
function drawL(){ls.textContent='';if(!d.list.length){ls.appendChild(el('div','msg',T.wempty));return}
d.list.forEach(function(s,ix){var row=el('div','wi');row.appendChild(favi(s,'lgw'));row.appendChild(el('div','nm',s));
var x=el('button','wx');x.type='button';x.setAttribute('aria-label',T.close);x.innerHTML="<svg viewBox='0 0 24 24'><path d='M6 6l12 12M18 6L6 18'/></svg>";
x.onclick=function(){d.list.splice(ix,1);drawL()};row.appendChild(x);ls.appendChild(row)})}
drawL();
function addS(){var v=wnorm(inp.value);if(!v)return true;
if(!wok(v)){er.textContent=T.werr;return false}
if(d.list.indexOf(v)>=0){er.textContent=T.wdup;return false}
if(d.list.length>=100){er.textContent=T.wmax;return false}
d.list.push(v);inp.value='';er.textContent='';drawL();return true}
pb.onclick=function(){addS()};
inp.onkeydown=function(e){if(e.key==='Enter'){e.preventDefault();addS()}};
inp.oninput=function(){er.textContent=''};
sv.onclick=function(){if(inp.value.trim()&&!addS())return;
sv.disabled=true;
fetch('https://onair.search/api?op=setsites&v='+encodeURIComponent(JSON.stringify(d))).catch(function(){}).then(function(){wsPushed=false;location.replace('https://onair.search/?q='+encodeURIComponent(Q)+'&t='+encodeURIComponent(document.getElementById('tin').value))})};
ov.onclick=function(e){if(e.target===ov)closeWS()};
document.body.appendChild(ov);document.body.style.overflow='hidden';plock(true);void ov.offsetWidth;ov.className='wso on';
try{history.pushState({ws:1},'');wsPushed=true}catch(e){}}
wsb.onclick=openWS;
window.addEventListener('popstate',function(){if(WSO){wsPushed=false;closeWS(true)}});
function before(p){var s={};for(var i=0;i<p;i++){var d=data[i];if(!d)continue;(d.top||[]).concat(d.common||[]).concat(d.single||[]).forEach(function(r){s[r.k]=1})}return s}
var ENG={};function noteEng(d){(d.engines||[]).forEach(function(x){ENG[x.n]=x})}
function ask(n){try{OnairBr.verify(n,Q)}catch(e){}}
window.afterVerify=function(){location.reload()};
function status(){bad.textContent='';for(var k in ENG){var x=ENG[k];if(x.ok||k==='Marginalia')continue;(function(n,c){var b=document.createElement('span');b.className='vb';b.textContent=n+': '+c+' \u00b7 Verify';b.onclick=function(){ask(n)};bad.appendChild(b);if(c==='captcha'){try{var key='va_'+n;if(!sessionStorage.getItem(key)){sessionStorage.setItem(key,'1');ask(n)}}catch(e){}}})(k,x.e||'failed')}}
function draw(p,fin){var box=boxes[p],d=data[p];box.textContent='';
if(!d){if(fin){counts[p]=0;if(p===0)box.appendChild(el('div','msg',T.none))}else box.appendChild(skel(p?2:4));return}
var seen=before(p),f=function(r){return !seen[r.k]&&!mineSeen[r.k]},c=(d.common||[]).filter(f),s=(d.single||[]).filter(f),tp=(d.top||[]).filter(f);
counts[p]=tp.length+c.length+s.length;
if(!counts[p]){if(!fin)box.appendChild(skel(p?2:4));else if(p===0)box.appendChild(el('div','msg',T.none));if(p===0)status();return}
var tt=function(){tp.forEach(function(r){box.appendChild(card(r))})};
if(p===0){tt();if(c.length)box.appendChild(el('div','lab',T.multi))}else{box.appendChild(el('div','lab',T.page+' '+(p+1)));tt()}
c.forEach(function(r){box.appendChild(card(r))});
if(s.length){if(p===0)box.appendChild(el('div','lab',T.one));s.forEach(function(r){box.appendChild(card(r))})}
if(p===0)status()}
function load(p,cb){var pend=3;
function one(set){fetch('https://onair.search/api?q='+encodeURIComponent(Q)+'&p='+(p+1)+'&set='+set).then(function(r){return r.json()}).then(function(d){data[p]=d;if(p===0)noteEng(d);draw(p,pend===1)}).catch(function(){}).then(function(){pend--;if(pend===0){draw(p,true);if(cb)cb()}})}
one('fast');one('slow');one('late')}
if(!Q){res.textContent='';return}
var webOn=false;
function startWeb(){if(webOn)return;webOn=true;
if(myOn)loadMine(function(n){if(myOnly)more.style.display=n>0?'block':'none'});
if(myOnly){res.textContent='';return}
var b0=el('div');boxes.push(b0);res.textContent='';res.appendChild(b0);b0.appendChild(skel(4));
load(0,function(){if(counts[0]>0)more.style.display='block'});}
more.onclick=function(){if(busy)return;busy=true;more.disabled=true;more.textContent=T.load;
if(myOnly){loadMine(function(n){busy=false;more.disabled=false;more.textContent=T.more;if(!n){more.style.display='none';mineEl.appendChild(el('div','msg',T.end))}});return}
var p=boxes.length,b=el('div');boxes.push(b);res.appendChild(b);b.appendChild(skel(2));
if(myOn)loadMine(null,b);
load(p,function(){busy=false;more.disabled=false;more.textContent=T.more;
if(!counts[p]){more.style.display='none';res.appendChild(el('div','msg',T.end))}})};
more.textContent=T.more;

var tabsEl=document.getElementById('tabs'),tin=document.getElementById('tin'),pw=document.getElementById('pw'),pm=document.getElementById('pm');
var M={},seq2=0;
function clampR(w,h){var r=w/h;return r>1.7?1.7:(r<0.6?0.6:r)}
function favi(h,cls){var lg=el('div',cls||'lgw'),sp=el('span',null,(site(h)||'?').charAt(0));lg.appendChild(sp);
var im=document.createElement('img');im.alt='';im.referrerPolicy='no-referrer';im.onload=function(){lg.className+=' ok'};im.onerror=function(){if(im.parentNode)im.parentNode.removeChild(im)};
im.src='https://www.google.com/s2/favicons?domain='+h+'&sz=128';lg.appendChild(im);return lg}
function tile(r){var a=el('a','im');a.href=r.u;a.style.animationDelay=Math.min(seq2++,8)*30+'ms';
var ph=el('div','ph'),known=r.w>0&&r.h>0;if(known)ph.style.aspectRatio=String(clampR(r.w,r.h));
var im=document.createElement('img');im.alt='';im.referrerPolicy='no-referrer';
im.onload=function(){if(!known&&im.naturalWidth>0&&im.naturalHeight>0)ph.style.aspectRatio=String(clampR(im.naturalWidth,im.naturalHeight))};
im.onerror=function(){if(a.parentNode)a.parentNode.removeChild(a)};im.src=r.i;ph.appendChild(im);a.appendChild(ph);
if(r.t)a.appendChild(el('div','it',r.t));a.appendChild(el('div','is',site(host(r.u))));
a.onclick=function(ev){ev.preventDefault();openIV(r);return false};return a}
var PQ=[],PB=0;
function fmtT(s){s=Math.round(s);var h=Math.floor(s/3600),m=Math.floor(s%3600/60),x=s%60;return h>0?h+':'+(m<10?'0':'')+m+':'+(x<10?'0':'')+x:m+':'+(x<10?'0':'')+x}
function probe(th,src){PQ.push([th,src]);pump()}
function pump(){while(PB<3&&PQ.length){var p=PQ.shift();PB++;(function(th,src){var v=document.createElement('video'),done=false;
function fin(){if(done)return;done=true;PB--;try{v.removeAttribute('src');v.load()}catch(e){}pump()}
v.preload='metadata';v.muted=true;v.onloadedmetadata=function(){var d=v.duration;if(isFinite(d)&&d>0&&!th.querySelector('.du'))th.appendChild(el('span','du',fmtT(d)));fin()};
v.onerror=fin;setTimeout(fin,8000);v.src=src})(p[0],p[1])}}
function vcard(r){var a=el('a','vc');a.href=r.u;a.style.animationDelay=Math.min(seq2++,8)*30+'ms';
var th=el('div','th'),im=document.createElement('img');im.alt='';im.referrerPolicy='no-referrer';im.onerror=function(){im.style.display='none'};im.src=r.i;th.appendChild(im);
if(r.d)th.appendChild(el('span','du',r.d));else if(r.v)probe(th,r.v);
var pl=el('span','pl');pl.innerHTML="<svg viewBox='0 0 24 24'><path d='M8 5.5v13l11-6.5z'/></svg>";th.appendChild(pl);a.appendChild(th);
a.appendChild(el('div','vt',r.t));
var h=host(r.u),vm=el('div','vm');vm.appendChild(favi(h));
var parts=[r.s||site(h),r.c,r.a].filter(function(x){return x});vm.appendChild(el('span',null,parts.join(' \u00b7 ')));a.appendChild(vm);return a}
var IV=null,ST=[],pushed=0;
function ivClose(){if(!IV)return;var v=IV;IV=null;ST=[];pushed=0;v.className='iv';setTimeout(function(){if(v.parentNode)v.parentNode.removeChild(v)},230);document.body.style.overflow=''}
function ivShow(r,isNew){
var v=IV;v.textContent='';v.scrollTop=0;
var bar=el('div','ib'),x=el('button','ix');x.type='button';x.setAttribute('aria-label',T.close);
x.innerHTML="<svg viewBox='0 0 24 24'><path d='M6 6l12 12M18 6L6 18'/></svg>";
x.onclick=function(){var n=pushed;ivClose();pushed=0;if(n>0){try{history.go(-n)}catch(e){}}};
bar.appendChild(x);bar.appendChild(el('div','isite',site(host(r.u))));v.appendChild(bar);
var big=el('div','ivb'),im=document.createElement('img');im.alt='';im.referrerPolicy='no-referrer';im.className='lo';im.src=r.i;big.appendChild(im);
if(r.k&&r.k!==r.i){var hi=new Image();hi.referrerPolicy='no-referrer';hi.onload=function(){if(hi.naturalWidth>0){im.src=r.k;im.className=''}};hi.src=r.k}else im.className='';
v.appendChild(big);
if(r.t)v.appendChild(el('div','itt',r.t));
v.appendChild(el('div','isub',crumbs(r.u)));
var go=el('a','go',T.visit);go.href=r.u;v.appendChild(go);
var rl=el('div','rl');rl.appendChild(el('div','lab',T.rel));v.appendChild(rl);
relGrid(rl,r)}
function relGrid(box,r){
var qs=(r.t||'').replace(/[^\w\u0080-\uffff ]+/g,' ').split(/\s+/).filter(Boolean).slice(0,8).join(' ');
var o={pages:0,seen:{},busy:false,cols:[el('div','mc'),el('div','mc')],h:[0,0],q:qs||Q,tried:false};
o.seen[r.k]=1;
var g=el('div','mg');g.appendChild(o.cols[0]);g.appendChild(o.cols[1]);box.appendChild(g);
var mb=el('button','more');mb.type='button';mb.style.display='none';mb.textContent=T.more;box.appendChild(mb);
function go(){if(o.busy)return;o.busy=true;var first=o.pages===0;
if(first)g.insertBefore(skel(2),g.firstChild);else{mb.disabled=true;mb.textContent=T.load}
fetch('https://onair.search/api?type=images&q='+encodeURIComponent(o.q)+'&p='+(o.pages+1)).then(function(x){return x.json()}).then(function(d){return d.items||[]}).catch(function(){return []}).then(function(items){
o.busy=false;mb.disabled=false;mb.textContent=T.more;
if(first)Array.prototype.slice.call(g.querySelectorAll(':scope > .sk')).forEach(function(n){g.removeChild(n)});
var fresh=items.filter(function(i){if(!i.k||o.seen[i.k])return false;o.seen[i.k]=1;return true});
if(first&&fresh.length<4&&o.q!==Q&&!o.tried){o.tried=true;o.q=Q;o.pages=0;fresh.forEach(function(i){delete o.seen[i.k]});go();return}
if(!fresh.length){mb.style.display='none';if(first)box.appendChild(el('div','msg',T.none));return}
o.pages++;
fresh.forEach(function(i){var c=o.h[0]<=o.h[1]?0:1;o.cols[c].appendChild(tile(i));o.h[c]+=(i.w>0&&i.h>0)?1/clampR(i.w,i.h):1});
mb.style.display='block'})}
mb.onclick=go;go()}
function openIV(r){
if(!IV){IV=el('div','iv');document.body.appendChild(IV);document.body.style.overflow='hidden';void IV.offsetWidth;IV.className='iv on';ST=[];pushed=0}
ST.push(r);try{history.pushState({iv:ST.length},'');pushed++}catch(e){}
ivShow(r,true)}
window.addEventListener('popstate',function(){
if(!IV)return;
if(pushed>0)pushed--;
ST.pop();
if(ST.length===0){ivClose();return}
ivShow(ST[ST.length-1],false)});
function mk(type){var o={box:el('div'),list:el('div'),more:el('button','more'),pages:0,seen:{},busy:false,cols:null,h:[0,0]};
o.more.type='button';o.more.style.display='none';o.more.textContent=T.more;o.box.appendChild(o.list);o.box.appendChild(o.more);pm.appendChild(o.box);
o.more.onclick=function(){if(!o.busy)fetchM(type,o)};M[type]=o;return o}
function fetchM(type,o){o.busy=true;var first=o.pages===0;
if(first){o.list.textContent='';o.list.appendChild(skel(4))}else{o.more.disabled=true;o.more.textContent=T.load}
fetch('https://onair.search/api?type='+type+'&q='+encodeURIComponent(Q)+'&p='+(o.pages+1)).then(function(r){return r.json()}).then(function(d){return d.items||[]}).catch(function(){return []}).then(function(items){
o.busy=false;o.more.disabled=false;o.more.textContent=T.more;
var fresh=items.filter(function(r){if(!r.k||o.seen[r.k])return false;o.seen[r.k]=1;
if(type==='videos'){var a='i|'+String(r.i||'').split('?')[0],b='t|'+host(r.u).replace(/^www\./,'')+'|'+String(r.t||'').toLowerCase().trim();if(o.seen[a]||o.seen[b])return false;o.seen[a]=1;o.seen[b]=1}
return true});
if(first){o.list.textContent='';if(!fresh.length){o.list.appendChild(el('div','msg',T.none));return}
if(type==='images'){o.cols=[el('div','mc'),el('div','mc')];var g=el('div','mg');g.appendChild(o.cols[0]);g.appendChild(o.cols[1]);o.list.appendChild(g);o.h=[0,0]}}
else if(!fresh.length){o.more.style.display='none';o.list.appendChild(el('div','msg',T.end));return}
o.pages++;
fresh.forEach(function(r){if(type==='images'){var i=o.h[0]<=o.h[1]?0:1;o.cols[i].appendChild(tile(r));o.h[i]+=(r.w>0&&r.h>0)?1/clampR(r.w,r.h):1}else o.list.appendChild(vcard(r))});
o.more.style.display='block'})}
function setTab(t){if(t!=='images'&&t!=='videos')t='all';tin.value=t;
Array.prototype.forEach.call(tabsEl.querySelectorAll('.tab'),function(b){if(b.getAttribute('data-t')===t)b.className='tab fx on';else b.className='tab fx'});
pw.style.display=t==='all'?'':'none';pm.style.display=t==='all'?'none':'';
try{history.replaceState(null,'','https://onair.search/?q='+encodeURIComponent(Q)+'&t='+t)}catch(e){}
if(t==='all'){startWeb();return}
for(var k in M){M[k].box.style.display=k===t?'':'none'}
var o=M[t]||mk(t);o.box.style.display='';if(o.pages===0&&!o.busy)fetchM(t,o)}
Array.prototype.forEach.call(tabsEl.querySelectorAll('.tab'),function(b){b.onclick=function(){setTab(b.getAttribute('data-t'))}});
setTab(TAB0);
})();
"""
        return pageHead(searchCss()) + bgfxHtml() +
            "<img class='slogo" + (if (light) " lt" else "") + "' alt='Onair Smart Search' src='" + SEARCH_LOGO + "'>" +
            "<button class='wsb fx' id='wsb' type='button'><svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='9'/><path d='M3 12h18M12 3c3 3.2 3 14.8 0 18M12 3c-3 3.2-3 14.8 0 18'/></svg><span>" + enc(t("wfrom")) + "</span><em id='wse'></em></button>" +
            "<form class='s' action='https://onair.search/' method='get'>" +
            "<svg viewBox='0 0 24 24'><circle cx='11' cy='11' r='6.5'/><path d='M16 16l4.5 4.5'/></svg>" +
            "<input name='q' type='search' autocomplete='off' placeholder='" + enc(t("ssph")) + "' value='" + enc(q) + "'>" +
            "<input type='hidden' name='t' id='tin' value='" + tab + "'></form>" +
            "<div class='tabs' id='tabs'>" + "<button class='tab fx on' type='button' data-t='all'><svg viewBox='0 0 24 24'><rect x='4' y='4' width='6.5' height='6.5' rx='1.6'/><rect x='13.5' y='4' width='6.5' height='6.5' rx='1.6'/><rect x='4' y='13.5' width='6.5' height='6.5' rx='1.6'/><rect x='13.5' y='13.5' width='6.5' height='6.5' rx='1.6'/></svg>" + enc(t("sall")) + "</button>" + "<button class='tab fx' type='button' data-t='images'><svg viewBox='0 0 24 24'><rect x='3.5' y='4.5' width='17' height='15' rx='3'/><circle cx='9' cy='10' r='1.6'/><path d='M4 17l5-4.5 3.5 3 3-2.5 4.5 4'/></svg>" + enc(t("simg")) + "</button>" + "<button class='tab fx' type='button' data-t='videos'><svg viewBox='0 0 24 24'><rect x='3.5' y='5' width='17' height='14' rx='3.5'/><path d='M10.2 9.2l4.6 2.8-4.6 2.8z'/></svg>" + enc(t("svid")) + "</button>" + "</div>" +
            "<div class='eng' id='eng'></div><div class='bad' id='bad'></div><div id='pw'><div id='mine'></div><div id='res'>" + sk + "</div>" +
            "<button class='more' id='more' type='button' style='display:none'></button></div><div id='pm' style='display:none'></div>" +
            "<script>" + START_JS + "</script><script>" + script + "</script></body></html>"
    }

    private fun errorHtml(failed: String): String {
        return pageHead() +
            "<div class='big'>" + SVG_WARN + "</div>" +
            "<h1>" + enc(t("errt")) + "</h1><p>" + enc(t("errb")) + "</p>" +
            "<a class='b' href='" + enc(failed) + "'>" + enc(t("retry")) + "</a></body></html>"
    }

    // ------------------------------------------------------------ look

    private fun dp(v: Int): Int = (v * ctx.resources.displayMetrics.density + 0.5f).toInt()

    // Same colours as the app itself (dark #080808 / light #f2f0eb), so the browser feels like part of it.
    private fun bgCol(): Int = if (light) 0xFFF2F0EB.toInt() else 0xFF080808.toInt()
    private fun textCol(): Int = if (light) 0xFF131313.toInt() else 0xFFF3F1EA.toInt()
    private fun subCol(): Int = if (light) 0xFF6B6860.toInt() else 0xFFA29F97.toInt()
    private fun lineCol(): Int = if (light) 0x1F000000 else 0x24FFFFFF
    private fun dlgCol(): Int = if (light) 0xFFF7F5F0.toInt() else 0xFF111111.toInt()
    private fun onAccent(): Int =
        if (ColorUtils.calculateLuminance(accent) > 0.55) 0xFF111111.toInt() else Color.WHITE

    /** The colour of the glow that appears around a pressed button. */
    private fun glowCol(): Int = withAlpha(accent, if (light) 0.45f else 0.85f)

    /** A glass surface like the app's own buttons and cards. r = corner radius in dp, -1 = fully round. */
    private fun glass(r: Int = -1, tint: Int = 0, glow: Int = 0, inset: Int = 0, top: Boolean = false, frost: Boolean = false): GlassDrawable =
        GlassDrawable(
            ctx.resources.displayMetrics.density,
            if (r < 0) -1f else dp(r).toFloat(),
            light, tint, glow, dp(inset).toFloat(), top, frost
        )

    private fun pillBg(focused: Boolean): GlassDrawable =
        if (focused) glass(-1, tint = accent, frost = true) else glass(-1, frost = true)

    /** Gives any view the same press feel as the app: shrinks a little, light vibration, springs back. */
    private fun pressable(v: View, onTap: () -> Unit) {
        v.isClickable = true
        v.setOnClickListener { onTap() }
        v.setOnTouchListener { view, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    buzz(view)
                    view.animate().scaleX(0.97f).scaleY(0.97f).setStartDelay(0).setDuration(90)
                        .setInterpolator(DecelerateInterpolator()).start()
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    view.animate().scaleX(1f).scaleY(1f).setStartDelay(0).setDuration(260)
                        .setInterpolator(OvershootInterpolator(2f)).start()
                }
            }
            false
        }
    }

    private fun applyTheme() {
        val tc = textCol()
        val a1: Int
        val a2: Int
        if (isMono()) {
            a1 = if (light) 0xFFFFFFFF.toInt() else 0xFF272727.toInt()
            a2 = if (light) 0xFFE4E1D9.toInt() else 0xFF1B1B1B.toInt()
        } else {
            a1 = withAlpha(accent, if (light) 0.12f else 0.16f)
            a2 = withAlpha(accent, if (light) 0.07f else 0.09f)
        }
        this.background = Ambient(bgCol(), a1, a2).also { it.shiftY = kb.toFloat() }
        web.setBackgroundColor(if (isStart(pageUrl) || hostOf(pageUrl) == SEARCH_HOST) Color.TRANSPARENT else bgCol())

        val gc = glowCol()
        closeBtn.tint(tc)
        closeBtn.glowColor(gc)
        closeBtn.background = glass(frost = true)
        reloadBtn.tint(tc)
        reloadBtn.glowColor(gc)
        lockIco.tint(subCol())
        lockIco.glowColor(gc)
        clearBtn.tint(subCol())
        clearBtn.glowColor(gc)
        urlPill.background = pillBg(urlBox.hasFocus())
        urlBox.setTextColor(tc)
        urlBox.setHintTextColor(subCol())
        urlBox.hint = t("ph")

        ptr.background = glass(-1, glow = accent, inset = 4, frost = true)
        ptrIco.tint(tc)
        ptrIco.glowColor(gc)
        loadBar.tint(accent)
        veil.setBackgroundColor(withAlpha(bgCol(), 0.94f))
        spin.tint(accent, lineCol())
        spin.background = glass(-1, glow = accent, inset = 10)

        for (b in listOf(navBack, navFwd, navHome, navNew, navMore)) {
            b.tint(tc)
            b.glowColor(gc)
        }
        navVideos.glowColor(gc)
        if (hits.isEmpty()) navVideos.tint(tc) else navVideos.tint(accent)
        if (hideAddressBar) {
            actions.background = null
            newCell.background = glass(-1, glow = accent, inset = 2, frost = true)
            navMore.background = glass(-1, glow = accent, inset = 2, frost = true)
        } else {
            actions.background = glass(frost = true)
            newCell.background = null
            navMore.background = null
        }
        val bd = GradientDrawable()
        bd.cornerRadius = dp(8).toFloat()
        bd.setColor(accent)
        badge.background = bd
        badge.setTextColor(onAccent())
        val tbg = GradientDrawable()
        tbg.cornerRadius = dp(8).toFloat()
        tbg.setColor(accent)
        tabBadge.background = tbg
        tabBadge.setTextColor(onAccent())

        pill.background = glass(-1, tint = accent, glow = accent, inset = 14)
        pill.setTextColor(tc)

        sheet.setBackgroundColor(if (light) 0x66000000 else 0xA6000000.toInt())
        val r = dp(26).toFloat()
        val pn = GradientDrawable()
        pn.cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
        pn.setColor(dlgCol())
        panel.background = LayerDrawable(arrayOf<Drawable>(pn, glass(26, top = true)))
        val hb = GradientDrawable()
        hb.cornerRadius = dp(2).toFloat()
        hb.setColor(if (light) 0x33000000 else 0x44FFFFFF)
        handle.background = hb
        sheetTitle.setTextColor(tc)
        sheetAct.background = glass(14)
        sheetAct.setTextColor(tc)
    }
}


// ---------------------------------------------------------------- Smart search engine
// Asks several search engines at the same time, reads their result pages, and merges the answers:
// links found in more than one engine go first, links found in one engine only go after them.
// No safe search, all regions. Engines in the "fast" group are read directly; Google and Startpage
// need a real browser engine, so they are loaded in a hidden page ("slow" group). Any engine can
// change its page or block the app at any time; the search page shows which engines worked.
private object SmartSearch {
    private const val K_HTML = 0
    private const val K_JSON = 1
    private const val K_WEB = 2

    private class Hit(val title: String, val url: String, val snip: String, val rank: Int)

    private class Eng(
        val name: String,
        val domain: String,
        val kind: Int,
        val slow: Boolean,
        val url: (String, Int) -> String,
        val cookie: String,
        val split: Regex,
        val link: Regex,
        val snip: Regex,
        val fix: (String) -> String?
    )

    private class Out(val eng: Eng, val ok: Boolean, val err: String, val hits: List<Hit>)

    private class Group(var title: String, val url: String, var snip: String, val rank: Int, val engIdx: Int) {
        val engines = LinkedHashSet<String>()
        var rankSum = rank
        var count = 1
    }

    @Volatile
    var appCtx: android.content.Context? = null
    var hostView: android.view.ViewGroup? = null

    private const val UA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    private val DOT = RegexOption.DOT_MATCHES_ALL
    private val NONE = Regex("^\\b$")
    private val pool = Executors.newFixedThreadPool(8)
    private val outsCache = object : LinkedHashMap<String, Pair<Long, List<Out>>>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Pair<Long, List<Out>>>?): Boolean = size > 40
    }
    private val ddgNext = object : LinkedHashMap<String, String>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?): Boolean = size > 40
    }

    // Reads the result links out of the page that is open in the hidden browser.
    private const val EXTRACT_JS = "(function(){var out=[],seen={};" +
        "document.querySelectorAll('h3, h2, [role=heading]').forEach(function(h){var a=h.closest('a')||h.querySelector('a');if(!a||!a.href)return;var u=a.href;" +
        "try{var x=new URL(u);if(/(^|\\.)google\\.[a-z.]+$/.test(x.hostname)&&x.pathname==='/url'){u=x.searchParams.get('q')||x.searchParams.get('url')||''}}catch(e){}" +
        "if(!/^https?:\\/\\//.test(u)||seen[u])return;var t=(h.innerText||h.textContent||'').trim();if(!t)return;" +
        "var c=a,s='';for(var i=0;i<6&&c.parentElement;i++){c=c.parentElement;var q=c.querySelector('[data-sncf],.VwiC3b,.description,p');" +
        "if(q&&q!==h&&!a.contains(q)){s=(q.innerText||'').trim();if(s.length>25)break}}" +
        "seen[u]=1;out.push({t:t,u:u,s:s})});" +
        "if(!out.length){document.querySelectorAll('a[href^=http]').forEach(function(a){if(out.length>=12)return;var u=a.href;" +
        "try{var x=new URL(u);if(/(^|\\.)google\\.[a-z.]+$/.test(x.hostname)&&x.pathname==='/url'){u=x.searchParams.get('q')||x.searchParams.get('url')||''}}catch(e){}" +
        "if(!/^https?:\\/\\//.test(u)||seen[u])return;try{if(new URL(u).hostname.indexOf(location.hostname.replace(/^www\\./,'').split('.')[0]+'.')>=0)return}catch(e){return}" +
        "var t='';(a.innerText||'').split('\\n').forEach(function(l){l=l.trim();if(l.length>t.length)t=l});" +
        "if(t.length<15)return;seen[u]=1;out.push({t:t,u:u,s:''})})}" +
        "var sm=[];document.querySelectorAll('h3, h2, [role=heading]').forEach(function(h,i){if(i>=3)return;var a=h.closest('a')||h.querySelector('a');sm.push(h.tagName.toLowerCase()+':'+(h.innerText||h.textContent||'').trim().slice(0,12)+'>'+(a?(a.getAttribute('href')||'').slice(0,30):'noA'))});" +
        "document.querySelectorAll('a[href^=http]').forEach(function(a,i){if(i<3)sm.push('a:'+a.getAttribute('href').slice(0,30))});" +
        "return JSON.stringify({u:location.href,r:out,d:{s:sm.join(' | '),t:(document.title||'').slice(0,40),h:document.querySelectorAll('h3, h2, [role=heading]').length,a:document.querySelectorAll('a[href^=http]').length,l:document.querySelectorAll('a[href]').length,u:document.querySelectorAll('a[href^=\"/url\"]').length,v:document.visibilityState}})})()"

    private fun dec(v: String): String = try { java.net.URLDecoder.decode(v, "UTF-8") } catch (_: Throwable) { v }
    private fun unamp(h: String): String = h.replace("&amp;", "&")

    private fun plainFix(h0: String): String? {
        val h = unamp(h0)
        return if (h.startsWith("http://") || h.startsWith("https://")) h else null
    }

    private fun ddgFix(h0: String): String? {
        val h = unamp(h0)
        if (h.contains("y.js") || h.contains("ad_provider") || h.contains("ad_domain")) return null
        val i = h.indexOf("uddg=")
        if (i >= 0) return plainFix(dec(h.substring(i + 5).substringBefore('&')))
        return plainFix(h)
    }

    // Google now gives result links as /goto?url=TOKEN. Try to read the real address from the token; if not possible keep the link (it redirects by itself).
    private fun googleFix(h0: String): String? {
        val h = unamp(h0)
        if (!h.startsWith("http")) return null
        val i = h.indexOf("/goto?url=")
        if (i < 0) return h
        try {
            val tok = dec(h.substring(i + 10).substringBefore('&'))
            val raw = android.util.Base64.decode(tok, android.util.Base64.URL_SAFE or android.util.Base64.NO_PADDING or android.util.Base64.NO_WRAP)
            val txt = String(raw, Charsets.ISO_8859_1)
            val m = Regex("https?://[\\x21-\\x7e]+").find(txt)
            if (m != null) return m.value
        } catch (_: Throwable) {}
        return h
    }

    private fun bingFix(h0: String): String? {
        val h = unamp(h0)
        if (!h.startsWith("http")) return null
        if (h.contains("bing.com/ck/a")) {
            val u = Regex("[?&]u=([^&]+)").find(h)?.groupValues?.get(1) ?: return null
            val s = dec(u)
            if (!s.startsWith("a1")) return null
            return try {
                plainFix(String(android.util.Base64.decode(s.substring(2), android.util.Base64.URL_SAFE), Charsets.UTF_8))
            } catch (_: Throwable) { null }
        }
        return h
    }

    private val engs: List<Eng> = listOf(
        Eng(
            "DuckDuckGo", "duckduckgo.com", K_HTML, false,
            { q, p -> "https://html.duckduckgo.com/html/?q=$q&kl=wt-wt&kp=-2" + (if (p > 1) "&s=" + ((p - 1) * 10) + "&dc=" + ((p - 1) * 10 + 1) else "") },
            "",
            Regex("class=\"[^\"]*result__body[^\"]*\""),
            Regex("<a\\b([^>]*result__a[^>]*)>(.*?)</a>", DOT),
            Regex("result__snippet[^>]*>(.*?)</(?:a|div|td)>", DOT),
            { h -> ddgFix(h) }
        ),
        Eng(
            "Bing", "bing.com", K_WEB, true,
            { q, p -> "https://www.bing.com/search?q=$q&adlt=off" + (if (p > 1) "&first=" + ((p - 1) * 10 + 1) else "") },
            "", NONE, NONE, NONE,
            { h -> bingFix(h) }
        ),
        Eng(
            "Brave", "brave.com", K_HTML, false,
            { q, p -> "https://search.brave.com/search?q=$q&source=web" + (if (p > 1) "&offset=" + (p - 1) else "") },
            "safesearch=off; country=all; useLocation=0",
            Regex("data-type=\"web\""),
            Regex("<a\\b([^>]*href=\"https?://[^\"]*\"[^>]*)>(.*?)</a>", DOT),
            Regex("class=\"[^\"]*(?:snippet-description|snippet-content)[^\"]*\"[^>]*>(.*?)</div>", DOT),
            { h -> plainFix(h) }
        ),
        Eng(
            "Marginalia", "marginalia-search.com", K_JSON, false,
            { q, p -> "https://api2.marginalia-search.com/search?query=$q&count=20&nsfw=0&page=$p" },
            "", NONE, NONE, NONE,
            { h -> plainFix(h) }
        ),
        Eng(
            "Google", "google.com", K_WEB, true,
            { q, p -> "https://www.google.com/search?q=$q&safe=off&pws=0&udm=14&start=" + ((p - 1) * 10) },
            "", NONE, NONE, NONE,
            { h -> googleFix(h) }
        ),
        Eng(
            "Startpage", "startpage.com", K_WEB, true,
            { q, p -> "https://www.startpage.com/sp/search?query=$q&cat=web&qadf=none&page=$p" },
            "", NONE, NONE, NONE,
            { h -> plainFix(h) }
        )
    )

    private fun clean(s: String): String =
        android.text.Html.fromHtml(s, android.text.Html.FROM_HTML_MODE_LEGACY).toString()
            .replace('\u00a0', ' ').replace(Regex("\\s+"), " ").trim()

    private fun attr(attrs: String, name: String): String? =
        Regex("\\b" + name + "\\s*=\\s*\"([^\"]*)\"").find(attrs)?.groupValues?.get(1)

    private fun titleFrom(inner: String): String {
        val m = Regex("class=\"[^\"]*\\btitle\\b[^\"]*\"[^>]*>(.*?)</div>", DOT).find(inner)
        return clean(m?.groupValues?.get(1) ?: inner).take(160)
    }

    private fun hostOf(u: String): String = try { android.net.Uri.parse(u).host ?: "" } catch (_: Throwable) { "" }

    private fun parse(e: Eng, html: String): List<Hit> {
        val starts = e.split.findAll(html).map { it.range.first }.toList()
        val out = ArrayList<Hit>()
        val seen = HashSet<String>()
        for (i in starts.indices) {
            val end = if (i + 1 < starts.size) starts[i + 1] else minOf(html.length, starts[i] + 8000)
            val seg = html.substring(starts[i], end)
            val m = e.link.find(seg) ?: continue
            val href = attr(m.groupValues[1], "href") ?: continue
            val url = e.fix(href) ?: continue
            val host = hostOf(url)
            if (host.isEmpty() || host.endsWith(e.domain)) continue
            val title = titleFrom(m.groupValues[2])
            if (title.isEmpty() || !seen.add(url)) continue
            val sn = e.snip.find(seg.substring(m.range.last + 1))?.groupValues?.get(1) ?: ""
            out.add(Hit(title, url, clean(sn).take(260), out.size))
        }
        return out
    }

    /** DuckDuckGo's "next page" button is a small form; its hidden fields are needed to open the next page. */
    private fun saveDdgNext(q: String, nextPage: Int, html: String) {
        try {
            val i = html.indexOf("value=\"Next\"")
            if (i < 0) return
            val s = html.lastIndexOf("<form", i)
            val e = html.indexOf("</form>", i)
            if (s < 0 || e < 0) return
            val parts = ArrayList<String>()
            for (m in Regex("<input\\b([^>]*)>").findAll(html.substring(s, e))) {
                val a = m.groupValues[1]
                val name = attr(a, "name") ?: continue
                if (attr(a, "type") != "hidden") continue
                parts.add(URLEncoder.encode(name, "UTF-8") + "=" + URLEncoder.encode(unamp(attr(a, "value") ?: ""), "UTF-8"))
            }
            if (parts.isNotEmpty()) synchronized(ddgNext) { ddgNext["$q|$nextPage"] = parts.joinToString("&") }
        } catch (_: Throwable) {
        }
    }

    private fun readBody(c: HttpURLConnection, max: Int = 1500000): String {
        val bos = java.io.ByteArrayOutputStream()
        val buf = ByteArray(16384)
        c.inputStream.use { s ->
            while (bos.size() < max) {
                val n = s.read(buf)
                if (n < 0) break
                bos.write(buf, 0, n)
            }
        }
        return bos.toString("UTF-8")
    }

    private fun fetchHtml(e: Eng, q: String, page: Int): Out {
        return try {
            val post: String? = if (e.name == "DuckDuckGo" && page > 1) synchronized(ddgNext) { ddgNext["$q|$page"] } else null
            val link = if (post != null) "https://html.duckduckgo.com/html/" else e.url(URLEncoder.encode(q, "UTF-8"), page)
            val c = URL(link).openConnection() as HttpURLConnection
            c.connectTimeout = 5000
            c.readTimeout = 7000
            c.instanceFollowRedirects = true
            c.setRequestProperty("User-Agent", UA)
            c.setRequestProperty("Accept", "text/html,application/xhtml+xml,*/*;q=0.8")
            c.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
            val saved = try { CookieManager.getInstance().getCookie("https://" + hostOf(link)) } catch (_: Throwable) { null }
            val ck = listOf(e.cookie, saved ?: "").filter { it.isNotEmpty() }.joinToString("; ")
            if (ck.isNotEmpty()) c.setRequestProperty("Cookie", ck)
            if (post != null) {
                c.requestMethod = "POST"
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
                c.setRequestProperty("Referer", "https://html.duckduckgo.com/")
                c.outputStream.use { it.write(post.toByteArray(Charsets.UTF_8)) }
            }
            val code = c.responseCode
            if (code !in 200..299) {
                c.disconnect()
                return Out(e, false, "HTTP $code", emptyList())
            }
            val body = readBody(c)
            c.disconnect()
            if (e.name == "DuckDuckGo") saveDdgNext(q, page + 1, body)
            val hits = parse(e, body)
            if (hits.isEmpty()) Out(e, false, if (Regex("captcha|anomaly|unusual traffic|verify you", RegexOption.IGNORE_CASE).containsMatchIn(body)) "captcha" else "blocked", hits) else Out(e, true, "", hits)
        } catch (t: Throwable) {
            Out(e, false, "failed", emptyList())
        }
    }

    private fun fetchJson(e: Eng, q: String, page: Int, attempt: Int = 0): Out {
        return try {
            val c = URL(e.url(URLEncoder.encode(q, "UTF-8"), page)).openConnection() as HttpURLConnection
            c.connectTimeout = 5000
            c.readTimeout = 7000
            c.setRequestProperty("User-Agent", UA)
            c.setRequestProperty("API-Key", "public")
            val code = c.responseCode
            if (code !in 200..299) {
                c.disconnect()
                if ((code == 503 || code == 429) && attempt < 2) {   // shared free key: wait a little and ask again
                    try { Thread.sleep(1200L * (attempt + 1)) } catch (_: Throwable) {}
                    return fetchJson(e, q, page, attempt + 1)
                }
                return Out(e, false, if (code == 503 || code == 429) "busy" else "HTTP $code", emptyList())
            }
            val body = readBody(c)
            c.disconnect()
            val arr = JSONObject(body).optJSONArray("results") ?: JSONArray()
            val out = ArrayList<Hit>()
            val seen = HashSet<String>()
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val url = plainFix(o.optString("url")) ?: continue
                val title = clean(o.optString("title")).take(160)
                if (title.isEmpty() || !seen.add(url)) continue
                out.add(Hit(title, url, clean(o.optString("description")).take(260), out.size))
            }
            if (out.isEmpty()) Out(e, false, "no results", out) else Out(e, true, "", out)
        } catch (t: Throwable) {
            Out(e, false, "failed", emptyList())
        }
    }

    /** Opens the search page in a hidden browser (Google and Startpage need a real browser) and reads the links from it. */
    private fun fetchWeb(e: Eng, q: String, page: Int): Out {
        val app = appCtx ?: return Out(e, false, "failed", emptyList())
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        val latch = java.util.concurrent.CountDownLatch(1)
        val result = arrayOfNulls<String>(1)
        val holder = arrayOfNulls<android.webkit.WebView>(1)
        main.post {
            try {
                val w = android.webkit.WebView(app)
                holder[0] = w
                w.settings.javaScriptEnabled = true
                w.settings.domStorageEnabled = true
                w.settings.blockNetworkImage = true
                w.settings.userAgentString = UA
                try {   // a page with size 0 x 0, or one that is not on screen, makes some sites show no results
                    val dm = app.resources.displayMetrics
                    val host = hostView
                    if (host != null) {
                        w.alpha = 0.01f
                        w.isClickable = false
                        w.setOnTouchListener { _, _ -> true }
                        host.addView(w, 0, android.widget.FrameLayout.LayoutParams(dm.widthPixels, dm.heightPixels))
                    } else {
                        w.layout(0, 0, dm.widthPixels, dm.heightPixels)
                    }
                } catch (_: Throwable) {}
                var tries = 0
                var started = false
                var submitted = false
                val viaForm = e.name == "Startpage" && page == 1
                fun grab() {
                    w.evaluateJavascript(EXTRACT_JS) { v ->
                        val s = try { org.json.JSONTokener(v).nextValue() as? String } catch (_: Throwable) { null }
                        val empty = s == null || s.contains("\"r\":[]")
                        if (empty && tries < (if (e.name == "Startpage") 6 else 3)) {
                            tries++
                            main.postDelayed({ grab() }, 1500)
                        } else {
                            result[0] = s
                            latch.countDown()
                        }
                    }
                }
                w.webViewClient = object : android.webkit.WebViewClient() {
                    override fun onPageFinished(view: android.webkit.WebView, url: String?) {
                        if (viaForm && !submitted) {   // Startpage: type the words in its own search box and press search
                            submitted = true
                            val qq = org.json.JSONObject.quote(q)
                            main.postDelayed({
                                view.evaluateJavascript("(function(){var i=document.querySelector('input[name=query]')||document.querySelector('input[type=search]')||document.querySelector('input[type=text]');if(!i||!i.form)return 'nobox';i.value=" + qq + ";var f=i.form;var c=f.querySelector('input[name=cat]');if(c)c.value='web';f.submit();return 'ok'})()") { }
                            }, 900)
                            return
                        }
                        if (started) return
                        started = true
                        main.postDelayed({ grab() }, 600)
                    }
                }
                // the empty header hides that the page is opened by an app (some sites block such requests)
                w.loadUrl(if (viaForm) "https://www.startpage.com/" else e.url(URLEncoder.encode(q, "UTF-8"), page), mapOf("X-Requested-With" to ""))
            } catch (t: Throwable) {
                latch.countDown()
            }
        }
        val done = try { latch.await(if (e.name == "Startpage") 18L else 11L, java.util.concurrent.TimeUnit.SECONDS) } catch (_: Throwable) { false }
        main.post {
            try {
                val w0 = holder[0]
                if (w0 != null) {
                    w0.stopLoading()
                    (w0.parent as? android.view.ViewGroup)?.removeView(w0)
                    w0.destroy()
                }
            } catch (_: Throwable) {
            }
        }
        val text = result[0]
        if (!done || text == null) return Out(e, false, "slow", emptyList())
        return try {
            val root = JSONObject(text)
            val at = root.optString("u")
            if (at.contains("/sorry") || at.contains("captcha", true)) return Out(e, false, "captcha", emptyList())
            if (at.contains("consent.")) return Out(e, false, "consent", emptyList())
            val arr = root.optJSONArray("r") ?: JSONArray()
            val out = ArrayList<Hit>()
            val seen = HashSet<String>()
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val url = e.fix(o.optString("u")) ?: continue
                val host = hostOf(url)
                if (host.isEmpty() || (host.endsWith(e.domain) && !url.contains("/goto?url="))) continue
                val title = clean(o.optString("t")).take(160)
                if (title.isEmpty() || !seen.add(url)) continue
                out.add(Hit(title, url, clean(o.optString("s")).take(260), out.size))
            }
            val dd = root.optJSONObject("d")
            if (out.isEmpty()) Out(e, false, "blocked" + (if (dd != null) " (" + dd.optString("t") + ", h" + dd.optInt("h") + ", a" + dd.optInt("a") + ", l" + dd.optInt("l") + ", u" + dd.optInt("u") + ", " + dd.optString("v") + ", " + dd.optString("s") + ")" else ""), out) else Out(e, true, "", out)
        } catch (t: Throwable) {
            Out(e, false, "failed", emptyList())
        }
    }

    /** The engine page the person opens to pass the engine's check (captcha). */
    fun verifyUrl(name: String, q: String): String? {
        val e = engs.firstOrNull { it.name == name } ?: return null
        return e.url(URLEncoder.encode(q, "UTF-8"), 1)
    }

    /** Same browser identity as the hidden search, so a solved check is accepted there too. */
    val verifyUa: String get() = UA

    /** After a check is solved the old failed answers must not be reused. */
    fun clearCache() {
        synchronized(outsCache) { outsCache.clear() }
    }

    private fun fetch(e: Eng, q: String, page: Int): Out = when (e.kind) {
        K_JSON -> fetchJson(e, q, page)
        K_WEB -> fetchWeb(e, q, page)
        else -> fetchHtml(e, q, page)
    }


    // ------------------------------------------------------------ images and videos (no engine names are shown)

    private val mediaCache = object : LinkedHashMap<String, Pair<Long, String>>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Pair<Long, String>>?): Boolean = size > 30
    }

    private fun get(link: String, referer: String? = null, cookie: String? = null, json: Boolean = false, max: Int = 1500000): String? {
        return try {
            val c = URL(link).openConnection() as HttpURLConnection
            c.connectTimeout = 5000
            c.readTimeout = 8000
            c.instanceFollowRedirects = true
            c.setRequestProperty("User-Agent", UA)
            c.setRequestProperty("Accept", if (json) "application/json, text/javascript, */*; q=0.01" else "text/html,application/xhtml+xml,*/*;q=0.8")
            c.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
            if (json) c.setRequestProperty("X-Requested-With", "XMLHttpRequest")
            if (referer != null) c.setRequestProperty("Referer", referer)
            if (cookie != null) c.setRequestProperty("Cookie", cookie)
            val code = c.responseCode
            if (code !in 200..299) {
                c.disconnect()
                null
            } else {
                val b = readBody(c, max)
                c.disconnect()
                b
            }
        } catch (_: Throwable) { null }
    }

    private fun unesc(h: String): String = h.replace("&quot;", "\"").replace("&#39;", "'").replace("&amp;", "&")

    private fun imgItem(title: String, page: String, thumb: String, full: String, w: Int, h: Int): JSONObject? {
        if (!thumb.startsWith("http") || !page.startsWith("http")) return null
        return JSONObject().put("t", clean(title).take(140)).put("u", page).put("i", thumb)
            .put("w", w).put("h", h).put("k", (if (full.startsWith("http")) full else thumb))
    }

    /** Any duration form (seconds, 1:02:03, PT1H2M3S) becomes "1:02:03" or "2:03"; empty when unknown. */
    private fun normDur(d0: String): String {
        val d = d0.trim()
        if (d.isEmpty()) return ""
        val sec = secOf(d)
        if (sec > 0) return fmtDur(sec)
        return ""
    }

    private fun secOf(s0: String): Long {
        val s = s0.trim()
        if (s.isEmpty()) return 0L
        val iso = isoSec(s)
        if (iso > 0) return iso
        s.toDoubleOrNull()?.let { return it.toLong() }
        if (Regex("^\\d{1,3}(:\\d{1,2}){1,2}$").matches(s)) {
            var t = 0L
            for (x in s.split(':')) t = t * 60 + (x.toLongOrNull() ?: 0L)
            return t
        }
        return 0L
    }

    private fun ytDur(id: String): Long {
        val b = get("https://www.youtube.com/watch?v=$id", null, "CONSENT=YES+1; SOCS=CAI", false, 1500000) ?: return 0L
        return Regex("\"lengthSeconds\":\"(\\d+)\"").find(b)?.groupValues?.get(1)?.toLongOrNull() ?: 0L
    }

    private fun dmDur(id: String): Long {
        val b = get("https://api.dailymotion.com/video/$id?fields=duration", null, null, true) ?: return 0L
        return try { JSONObject(b).optLong("duration", 0L) } catch (_: Throwable) { 0L }
    }

    private fun vidItem(title: String, url: String, thumb: String, dur: String, src: String, by: String, age: String): JSONObject? {
        if (!url.startsWith("http") || !thumb.startsWith("http") || title.isBlank()) return null
        return JSONObject().put("t", clean(title).take(160)).put("u", url).put("i", thumb)
            .put("d", normDur(dur)).put("s", src).put("c", clean(by).take(60)).put("a", age).put("k", norm(url))
    }

    /** DuckDuckGo hands out a short-lived token (vqd) first; its image/video data needs it. */
    private fun ddgVqd(q: String, kind: String): String? {
        val b = get("https://duckduckgo.com/?q=" + URLEncoder.encode(q, "UTF-8") + "&iax=" + kind + "&ia=" + kind) ?: return null
        val m = Regex("vqd=[\"']?([0-9][0-9-]{8,})").find(b) ?: Regex("vqd=([^&\"'\\s]+)").find(b) ?: return null
        return m.groupValues[1]
    }

    private fun ddgImages(q: String, page: Int): List<JSONObject> {
        val vqd = ddgVqd(q, "images") ?: return emptyList()
        val body = get(
            "https://duckduckgo.com/i.js?l=wt-wt&o=json&q=" + URLEncoder.encode(q, "UTF-8") + "&vqd=" + vqd +
                "&f=,,,,,&p=-2&s=" + ((page - 1) * 100),
            "https://duckduckgo.com/", null, true
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        try {
            val arr = JSONObject(body).optJSONArray("results") ?: return out
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                imgItem(o.optString("title"), o.optString("url"), o.optString("thumbnail"), o.optString("image"),
                    o.optInt("width"), o.optInt("height"))?.let { out.add(it) }
            }
        } catch (_: Throwable) {}
        return out
    }

    private fun bingImages(q: String, page: Int): List<JSONObject> {
        val body = get(
            "https://www.bing.com/images/search?q=" + URLEncoder.encode(q, "UTF-8") + "&first=" + ((page - 1) * 35 + 1) + "&count=35&adlt=off",
            null, "SRCHHPGUSR=ADLT=OFF", false, 3000000
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        for (m in Regex("<a\\b[^>]*\\bclass=\"iusc\"[^>]*>").findAll(body)) {
            try {
                val mm = Regex("\\sm=\"([^\"]*)\"").find(m.value)?.groupValues?.get(1) ?: continue
                val o = JSONObject(unesc(mm))
                imgItem(o.optString("t"), o.optString("purl"), o.optString("turl"), o.optString("murl"), 0, 0)?.let { out.add(it) }
            } catch (_: Throwable) {}
        }
        return out
    }

    private fun ddgVideos(q: String, page: Int): List<JSONObject> {
        val vqd = ddgVqd(q, "videos") ?: return emptyList()
        val body = get(
            "https://duckduckgo.com/v.js?l=wt-wt&o=json&sr=1&q=" + URLEncoder.encode(q, "UTF-8") + "&vqd=" + vqd +
                "&f=,,,,,&p=-2&s=" + ((page - 1) * 60),
            "https://duckduckgo.com/", null, true
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        try {
            val arr = JSONObject(body).optJSONArray("results") ?: return out
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val im = o.optJSONObject("images")
                val th = im?.optString("medium").orEmpty().ifEmpty { im?.optString("large").orEmpty() }.ifEmpty { im?.optString("small").orEmpty() }
                val url = o.optString("content")
                val src = o.optString("publisher").ifEmpty { hostOf(url).removePrefix("www.") }
                val age = o.optString("published").take(10)
                vidItem(o.optString("title"), url, th, o.optString("duration"), src, o.optString("uploader"), age)?.let { out.add(it) }
            }
        } catch (_: Throwable) {}
        return out
    }

    private fun bingVideos(q: String, page: Int): List<JSONObject> {
        val body = get(
            "https://www.bing.com/videos/search?q=" + URLEncoder.encode(q, "UTF-8") + "&first=" + ((page - 1) * 30 + 1) + "&adlt=off",
            null, "SRCHHPGUSR=ADLT=OFF", false, 3000000
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        for (m in Regex("\\bvrhm=(?:\"([^\"]*)\"|'([^']*)')").findAll(body)) {
            try {
                val raw = m.groupValues[1].ifEmpty { m.groupValues[2] }
                val o = JSONObject(unesc(raw))
                val url = o.optString("pgurl").ifEmpty { o.optString("murl") }
                val title = o.optString("vt").ifEmpty { o.optString("t") }
                vidItem(title, url, o.optString("turl"), o.optString("du"), hostOf(url).removePrefix("www."), o.optString("ct"), "")?.let { out.add(it) }
            } catch (_: Throwable) {}
        }
        return out
    }

    private fun ytText(o: JSONObject?): String {
        if (o == null) return ""
        o.optString("simpleText").let { if (it.isNotEmpty()) return it }
        val r = o.optJSONArray("runs") ?: return ""
        val sb = StringBuilder()
        for (i in 0 until r.length()) sb.append(r.optJSONObject(i)?.optString("text").orEmpty())
        return sb.toString()
    }

    private fun ytWalk(n: Any?, out: ArrayList<JSONObject>) {
        if (out.size >= 30) return
        if (n is JSONObject) {
            val v = n.optJSONObject("videoRenderer")
            if (v != null) {
                val id = v.optString("videoId")
                if (id.isNotEmpty()) {
                    vidItem(
                        ytText(v.optJSONObject("title")), "https://www.youtube.com/watch?v=$id",
                        "https://i.ytimg.com/vi/$id/hqdefault.jpg", ytText(v.optJSONObject("lengthText")), "YouTube",
                        ytText(v.optJSONObject("ownerText")), ytText(v.optJSONObject("publishedTimeText"))
                    )?.let { out.add(it) }
                }
                return
            }
            val it = n.keys()
            while (it.hasNext()) ytWalk(n.opt(it.next()), out)
        } else if (n is JSONArray) {
            for (i in 0 until n.length()) ytWalk(n.opt(i), out)
        }
    }

    /** YouTube's own search page (first page only). */
    private fun ytVideos(q: String, page: Int): List<JSONObject> {
        if (page > 1) return emptyList()
        val body = get(
            "https://www.youtube.com/results?search_query=" + URLEncoder.encode(q, "UTF-8") + "&sp=EgIQAQ%253D%253D",
            null, "CONSENT=YES+1; SOCS=CAI", false, 4000000
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        try {
            val i = body.indexOf("ytInitialData = ")
            if (i < 0) return out
            val st = body.indexOf('{', i)
            val en = body.indexOf(";</script>", st)
            if (st < 0 || en < 0) return out
            ytWalk(JSONObject(body.substring(st, en)), out)
        } catch (_: Throwable) {}
        return out
    }

    private fun fmtDur(sec: Long): String {
        if (sec <= 0) return ""
        val h = sec / 3600
        val m = (sec % 3600) / 60
        val x = sec % 60
        return if (h > 0) String.format("%d:%02d:%02d", h, m, x) else String.format("%d:%02d", m, x)
    }

    /** Dailymotion's public search (no key needed). */
    private fun dmVideos(q: String, page: Int): List<JSONObject> {
        val body = get(
            "https://api.dailymotion.com/videos?search=" + URLEncoder.encode(q, "UTF-8") +
                "&fields=title,url,thumbnail_360_url,duration,owner.screenname,created_time&sort=relevance&limit=20&page=" + page,
            null, null, true
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        try {
            val arr = JSONObject(body).optJSONArray("list") ?: return out
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val ct = o.optLong("created_time", 0L)
                val age = if (ct > 0) java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).format(java.util.Date(ct * 1000L)) else ""
                vidItem(
                    o.optString("title"), o.optString("url"), o.optString("thumbnail_360_url"),
                    fmtDur(o.optLong("duration", 0L)), "Dailymotion", o.optString("owner.screenname"), age
                )?.let { out.add(it) }
            }
        } catch (_: Throwable) {}
        return out
    }

    /** Sepia Search: videos from many independent PeerTube sites at once. */
    private fun sepiaVideos(q: String, page: Int): List<JSONObject> {
        val body = get(
            "https://sepiasearch.org/api/v1/search/videos?search=" + URLEncoder.encode(q, "UTF-8") +
                "&start=" + ((page - 1) * 20) + "&count=20&sort=-match&nsfw=false",
            null, null, true
        ) ?: return emptyList()
        val out = ArrayList<JSONObject>()
        try {
            val arr = JSONObject(body).optJSONArray("data") ?: return out
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val url = o.optString("url")
                val th = o.optString("thumbnailUrl").ifEmpty { o.optString("previewUrl") }
                val by = o.optJSONObject("account")?.optString("displayName").orEmpty()
                vidItem(
                    o.optString("name"), url, th, fmtDur(o.optLong("duration", 0L)),
                    hostOf(url).removePrefix("www."), by, o.optString("publishedAt").take(10)
                )?.let { out.add(it) }
            }
        } catch (_: Throwable) {}
        return out
    }

    private fun vHost(u: String): String {
        val h = hostOf(u).lowercase().removePrefix("www.").removePrefix("m.")
        return if (h == "youtu.be") "youtube.com" else h
    }

    /** No website fills the first part of the list: at most 3 videos per site first, the rest follow after. */
    private fun spread(all: List<JSONObject>): List<JSONObject> {
        val count = HashMap<String, Int>()
        val first = ArrayList<JSONObject>()
        val rest = ArrayList<JSONObject>()
        for (o in all) {
            val h = vHost(o.optString("u"))
            val n = count[h] ?: 0
            if (n < 3) { first.add(o); count[h] = n + 1 } else rest.add(o)
        }
        return first + rest
    }

    // ---- videos that sit inside the websites found by the "All" tab for the same keyword
    private val scrapePool = Executors.newFixedThreadPool(24)
    private val skipExt = Regex("\\.(pdf|jpe?g|png|gif|webp|zip|rar|mp3|mp4|apk|docx?|xlsx?|pptx?)(\\?.*)?$", RegexOption.IGNORE_CASE)

    private fun metaContent(html: String, key: String): String? {
        val k = Regex.escape(key)
        val a = Regex("<meta[^>]+(?:property|name)=[\"']" + k + "[\"'][^>]*?content=[\"']([^\"']*)[\"']", RegexOption.IGNORE_CASE).find(html)
        val b = if (a != null) a else Regex("<meta[^>]+content=[\"']([^\"']*)[\"'][^>]*?(?:property|name)=[\"']" + k + "[\"']", RegexOption.IGNORE_CASE).find(html)
        return b?.groupValues?.get(1)?.let { unesc(it) }
    }

    private fun isoSec(s: String): Long {
        val m = Regex("PT(?:(\\d+)H)?(?:(\\d+)M)?(?:(\\d+)(?:\\.\\d+)?S)?").find(s.trim()) ?: return 0L
        val h = m.groupValues[1].toLongOrNull() ?: 0L
        val mi = m.groupValues[2].toLongOrNull() ?: 0L
        val x = m.groupValues[3].toLongOrNull() ?: 0L
        return h * 3600 + mi * 60 + x
    }

    private fun ldStr(o: JSONObject, key: String): String {
        val v = o.opt(key)
        return when (v) {
            is String -> v
            is JSONArray -> {
                val f = v.opt(0)
                if (f is String) f else (f as? JSONObject)?.optString("url").orEmpty()
            }
            is JSONObject -> v.optString("url")
            else -> ""
        }
    }

    private fun ldWalk(n: Any?, out: ArrayList<JSONObject>, depth: Int) {
        if (depth > 6 || out.size >= 4) return
        if (n is JSONObject) {
            val ty = n.opt("@type")
            val isVid = (ty is String && ty == "VideoObject") ||
                (ty is JSONArray && (0 until ty.length()).any { i -> ty.optString(i) == "VideoObject" })
            if (isVid) out.add(n)
            val ks = n.keys()
            while (ks.hasNext()) ldWalk(n.opt(ks.next()), out, depth + 1)
        } else if (n is JSONArray) {
            for (i in 0 until n.length()) ldWalk(n.opt(i), out, depth + 1)
        }
    }

    /** Reads one web page and returns the videos it holds (up to 2): structured data, og:video, <video poster>, YouTube/Dailymotion embeds. */
    private fun videosOnPage(pageUrl: String): List<JSONObject> {
        val html = get(pageUrl, null, null, false, 700000) ?: return emptyList()
        val base = try { java.net.URI(pageUrl) } catch (_: Throwable) { return emptyList() }
        fun abs(x: String): String {
            val t = unesc(x).trim()
            if (t.isEmpty()) return ""
            return try {
                (if (t.startsWith("//")) "https:$t" else base.resolve(t).toString()).replaceFirst("http://", "https://")
            } catch (_: Throwable) { "" }
        }
        val titleTag = Regex("<title[^>]*>(.*?)</title>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).find(html)?.groupValues?.get(1)
        val pageTitle = unesc(metaContent(html, "og:title") ?: titleTag ?: "").trim()
        val pageThumb = metaContent(html, "og:image") ?: ""
        val site = vHost(pageUrl)
        val found = ArrayList<JSONObject>()
        val seenT = HashSet<String>()
        val seenTitle = HashSet<String>()
        fun add(title: String, thumb: String, dur: Long, by: String, age: String, id: String, file: String = "") {
            if (found.size >= 5) return
            val th = abs(thumb)
            if (th.isEmpty() || !seenT.add(th)) return
            if (!seenTitle.add(title.ifBlank { pageTitle }.lowercase().trim())) return
            val item = vidItem(title.ifBlank { pageTitle }, pageUrl, th, fmtDur(dur), site, by, age) ?: return
            item.put("k", norm(pageUrl) + "#" + id.ifEmpty { th })
            if (file.isNotEmpty() && dur <= 0L) { val fu = abs(file); if (fu.startsWith("http")) item.put("v", fu) }
            found.add(item)
        }
        // 1) structured data (JSON-LD VideoObject)
        for (m in Regex("<script[^>]+type=[\"']application/ld\\+json[\"'][^>]*>(.*?)</script>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).findAll(html)) {
            try {
                val txt = m.groupValues[1].trim()
                val root: Any = if (txt.startsWith("[")) JSONArray(txt) else JSONObject(txt)
                val vids = ArrayList<JSONObject>()
                ldWalk(root, vids, 0)
                for (v in vids) {
                    add(unesc(v.optString("name")), ldStr(v, "thumbnailUrl"), maxOf(secOf(v.optString("duration")), secOf(v.optString("timeRequired"))), "",
                        v.optString("uploadDate").take(10), v.optString("contentUrl").ifEmpty { v.optString("embedUrl") })
                }
            } catch (_: Throwable) {}
        }
        // 2) Open Graph video tags
        if (found.isEmpty()) {
            val ogv = metaContent(html, "og:video") ?: metaContent(html, "og:video:url") ?: metaContent(html, "og:video:secure_url")
            val ogt = metaContent(html, "og:type") ?: ""
            if (ogv != null || ogt.startsWith("video")) {
                val d = secOf(metaContent(html, "video:duration") ?: metaContent(html, "og:video:duration") ?: "0")
                val ogf = if (ogv != null && Regex("\\.(mp4|webm|m3u8)", RegexOption.IGNORE_CASE).containsMatchIn(ogv)) ogv else ""
                add(metaContent(html, "og:title") ?: pageTitle, pageThumb, d, "", "", ogv ?: "og", ogf)
            }
        }
        // 3) <video> players (poster picture, or the page picture when there is no poster)
        if (found.size < 5) {
            for (m in Regex("<video\\b([^>]*)>(.*?)</video>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).findAll(html)) {
                val attrs = m.groupValues[1]
                val inner = m.groupValues[2]
                val poster = Regex("\\bposter=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(attrs)?.groupValues?.get(1) ?: ""
                val vsrc = Regex("\\bsrc=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(attrs)?.groupValues?.get(1)
                    ?: Regex("<source[^>]+src=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(inner)?.groupValues?.get(1) ?: ""
                if (poster.isEmpty() && vsrc.isEmpty()) continue
                add(pageTitle, poster.ifEmpty { pageThumb }, 0L, "", "", "v" + vsrc, vsrc)
            }
        }
        // 4) embedded players: YouTube, Dailymotion and any other player frame
        if (found.size < 5) {
            for (m in Regex("<iframe[^>]+src=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).findAll(html)) {
                val src = unesc(m.groupValues[1])
                val y = Regex("(?:youtube\\.com|youtube-nocookie\\.com)/embed/([A-Za-z0-9_-]{11})").find(src)?.groupValues?.get(1)
                val d = Regex("dailymotion\\.com/embed/video/([A-Za-z0-9]+)").find(src)?.groupValues?.get(1)
                if (y != null) add(pageTitle, "https://i.ytimg.com/vi/$y/hqdefault.jpg", ytDur(y), "", "", "yt$y")
                else if (d != null) add(pageTitle, "https://www.dailymotion.com/thumbnail/video/$d", dmDur(d), "", "", "dm$d")
                else if (Regex("player|/embed/|/video", RegexOption.IGNORE_CASE).containsMatchIn(src) &&
                    !Regex("doubleclick|googlesyndication|recaptcha|google\\.com/maps|/plugins/like|adserver", RegexOption.IGNORE_CASE).containsMatchIn(src))
                    add(pageTitle, pageThumb, 0L, "", "", "f$src")
            }
        }
        // 5) a direct video file (mp4 / webm / m3u8) written in the page
        if (found.size < 5 && pageThumb.isNotEmpty()) {
            val f = Regex("(?:https?:)?//[^\"'\\s<>\\\\]+\\.(?:mp4|webm|m3u8)(?:\\?[^\"'\\s<>\\\\]*)?", RegexOption.IGNORE_CASE).find(html)
            if (f != null) add(pageTitle, pageThumb, 0L, "", "", "f" + f.value, f.value)
        }
        return found
    }

    private val skipImg = Regex("\\.(svg|gif|ico)(\\?.*)?$|logo|icon|sprite|avatar|pixel|spacer|blank|placeholder|emoji", RegexOption.IGNORE_CASE)

    /** Reads one web page and returns up to 4 pictures from it: og:image / twitter:image first, then the big <img> pictures. */
    private fun imagesOnPage(pageUrl: String): List<JSONObject> {
        val html = get(pageUrl, null, null, false, 700000) ?: return emptyList()
        val base = try { java.net.URI(pageUrl) } catch (_: Throwable) { return emptyList() }
        fun abs(x: String): String {
            val t = unesc(x).trim()
            if (t.isEmpty() || t.startsWith("data:")) return ""
            return try {
                (if (t.startsWith("//")) "https:$t" else base.resolve(t).toString()).replaceFirst("http://", "https://")
            } catch (_: Throwable) { "" }
        }
        val titleTag = Regex("<title[^>]*>(.*?)</title>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).find(html)?.groupValues?.get(1)
        val title = unesc(metaContent(html, "og:title") ?: titleTag ?: "").trim()
        val out = ArrayList<JSONObject>()
        val seen = HashSet<String>()
        fun add(src: String) {
            if (out.size >= 4) return
            val u = abs(src)
            if (u.isEmpty() || !seen.add(u) || skipImg.containsMatchIn(u)) return
            imgItem(title, pageUrl, u, u, 0, 0)?.let { out.add(it) }
        }
        add(metaContent(html, "og:image") ?: "")
        add(metaContent(html, "twitter:image") ?: "")
        for (m in Regex("<img\\b[^>]*>", RegexOption.IGNORE_CASE).findAll(html)) {
            if (out.size >= 4) break
            val tag = m.value
            val w = Regex("\\bwidth=[\"']?(\\d+)", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1)?.toIntOrNull()
            val h = Regex("\\bheight=[\"']?(\\d+)", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1)?.toIntOrNull()
            if ((w != null && w < 120) || (h != null && h < 120)) continue
            val src = Regex("\\b(?:data-src|data-lazy-src|data-original)=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1)
                ?: Regex("\\bsrc=[\"']([^\"']+)[\"']", RegexOption.IGNORE_CASE).find(tag)?.groupValues?.get(1)
                ?: continue
            add(src)
        }
        return out
    }

    /** Pictures found inside the pages of the person's own websites ("I wanna see from"). */
    private fun mineImages(q: String, page: Int): List<JSONObject> {
        val start = System.currentTimeMillis()
        val urls = mineUrls(q, page)
        if (urls.isEmpty()) return emptyList()
        val futs = urls.map { u ->
            scrapePool.submit(java.util.concurrent.Callable<List<JSONObject>> { try { imagesOnPage(u) } catch (_: Throwable) { emptyList() } })
        }
        val out = ArrayList<JSONObject>()
        for (f in futs) {
            try { out.addAll(f.get(maxOf(1L, start + 18000L - System.currentTimeMillis()), java.util.concurrent.TimeUnit.MILLISECONDS)) }
            catch (_: Throwable) { f.cancel(true) }
        }
        return out
    }

    /** Source pages of the Images tab for this keyword. */
    private fun imagePageUrls(q: String, page: Int): List<String> {
        val body = try { media(q, "images", page, false) } catch (_: Throwable) { return emptyList() }
        val out = ArrayList<String>()
        try {
            val arr = JSONObject(body).optJSONArray("items") ?: return out
            for (i in 0 until arr.length()) {
                val u = arr.optJSONObject(i)?.optString("u").orEmpty()
                if (u.startsWith("http")) out.add(u)
            }
        } catch (_: Throwable) {}
        return out
    }

    /** Pages to look into for videos: the websites of the "All" tab (same cache, so usually no new search) mixed with the pages the Images tab results come from. */
    private fun pageUrls(q: String, page: Int): List<String> {
        val imgF = pool.submit(java.util.concurrent.Callable<List<String>> { imagePageUrls(q, page) })
        val mineF = pool.submit(java.util.concurrent.Callable<List<String>> { mineUrls(q, page) })
        val web = ArrayList<String>()
        val onlyMine = myOnly && mySites.isNotEmpty()
        try {
            val root = JSONObject(if (onlyMine) "{}" else try { run(q, page, "fast") } catch (_: Throwable) { "{}" })
            for (key in listOf("common", "single")) {
                val arr = root.optJSONArray(key) ?: continue
                for (i in 0 until arr.length()) web.add(arr.optJSONObject(i)?.optString("u").orEmpty())
            }
        } catch (_: Throwable) {}
        web.addAll(0, try { mineF.get(13000L, java.util.concurrent.TimeUnit.MILLISECONDS) } catch (_: Throwable) { mineF.cancel(true); emptyList<String>() })
        val img = try { imgF.get(7000L, java.util.concurrent.TimeUnit.MILLISECONDS) } catch (_: Throwable) { imgF.cancel(true); emptyList<String>() }
        val out = ArrayList<String>()
        val perHost = HashMap<String, Int>()
        val seen = HashSet<String>()
        var i = 0
        while ((i < web.size || i < img.size) && out.size < 60) {
            for (l in listOf(web, img)) {
                if (i >= l.size) continue
                val u = l[i]
                if (!u.startsWith("http") || skipExt.containsMatchIn(u)) continue
                val h = vHost(u)
                if (h == "youtube.com" || h == "youtu.be") continue
                val n = perHost[h] ?: 0
                if (n >= 3 || !seen.add(norm(u))) continue
                perHost[h] = n + 1
                out.add(u)
            }
            i++
        }
        return out
    }

    private fun pageVideos(q: String, page: Int): List<JSONObject> {
        val start = System.currentTimeMillis()
        val urls = pageUrls(q, page)
        if (urls.isEmpty()) return emptyList()
        val futs = urls.map { u ->
            scrapePool.submit(java.util.concurrent.Callable<List<JSONObject>> { try { videosOnPage(u) } catch (_: Throwable) { emptyList() } })
        }
        val out = ArrayList<JSONObject>()
        for (f in futs) {
            try { out.addAll(f.get(maxOf(1L, start + 24000L - System.currentTimeMillis()), java.util.concurrent.TimeUnit.MILLISECONDS)) }
            catch (_: Throwable) { f.cancel(true) }
        }
        return out
    }

    @Volatile var mySites: List<String> = emptyList()
    @Volatile var myOnly = false

    private val webGate = java.util.concurrent.Semaphore(2)

    /** Pages of the given websites for this keyword. DuckDuckGo and Brave are read directly; when both give nothing (common on phone data) the hidden browser asks Bing. Many websites are asked together in one query. */
    private fun siteHits(q: String, ds: List<String>, page: Int): List<JSONObject> {
        val sq = if (ds.size == 1) "$q site:${ds[0]}" else q + " (" + ds.joinToString(" OR ") { "site:$it" } + ")"
        val out = ArrayList<JSONObject>()
        val perHost = HashMap<String, Int>()
        for (name in listOf("DuckDuckGo", "Brave", "Bing")) {
            val e = engs.firstOrNull { it.name == name } ?: continue
            val o = try {
                if (e.kind == K_WEB) {
                    if (!webGate.tryAcquire(6, java.util.concurrent.TimeUnit.SECONDS)) continue
                    try { fetch(e, sq, page) } finally { webGate.release() }
                } else fetch(e, sq, page)
            } catch (_: Throwable) { null } ?: continue
            for (h in o.hits) {
                if (!h.url.startsWith("http")) continue
                val hh = vHost(h.url)
                val d = ds.firstOrNull { hh == it || hh.endsWith(".$it") } ?: continue
                val n = perHost[d] ?: 0
                if (n >= 3) continue
                perHost[d] = n + 1
                out.add(JSONObject().put("t", clean(h.title).take(160)).put("u", h.url).put("s", h.snip).put("k", norm(h.url)).put("e", JSONArray()))
            }
            if (out.isNotEmpty()) break
        }
        return out
    }

    /** Results found inside the websites the person added ("I wanna see from"). */
    fun mine(q: String, page: Int): String {
        val sites = mySites
        if (sites.isEmpty() || q.isEmpty()) return "{\"items\":[]}"
        val key = "mine|$q|$page|" + sites.joinToString(",")
        synchronized(mediaCache) {
            val c = mediaCache[key]
            if (c != null && System.currentTimeMillis() - c.first < 300000L) return c.second
        }
        val start = System.currentTimeMillis()
        val vq = variants(q)
        val futs = sites.chunked(if (sites.size <= 6) 1 else 5).map { g -> pool.submit(java.util.concurrent.Callable<List<JSONObject>> {
            val r = ArrayList<JSONObject>()
            try { r.addAll(siteHits(q, g, page)) } catch (_: Throwable) {}
            for (v in vq) { try { r.addAll(siteHits(v, g, page)) } catch (_: Throwable) {} }
            r
        }) }
        val lists = futs.map { f ->
            try { f.get(maxOf(1L, start + (if (vq.isEmpty()) 12000L else 22000L) - System.currentTimeMillis()), java.util.concurrent.TimeUnit.MILLISECONDS) }
            catch (_: Throwable) { f.cancel(true); emptyList<JSONObject>() }
        }
        val seen = HashSet<String>()
        val arr = JSONArray()
        var i = 0
        while (lists.any { i < it.size }) {
            for (l in lists) if (i < l.size && seen.add(l[i].optString("k"))) arr.put(l[i])
            i++
        }
        val arr2 = if (vq.isEmpty()) arr else {
            val all = (0 until arr.length()).map { arr.getJSONObject(it) }
            val a2 = JSONArray()
            for (o in all.filter { titleBoost(it.optString("t")) } + all.filter { !titleBoost(it.optString("t")) }) a2.put(o)
            a2
        }
        val body = JSONObject().put("items", arr2).toString()
        if (arr2.length() > 0) synchronized(mediaCache) { mediaCache[key] = Pair(System.currentTimeMillis(), body) }
        return body
    }

    private fun mineUrls(q: String, page: Int): List<String> {
        if (mySites.isEmpty()) return emptyList()
        val out = ArrayList<String>()
        try {
            val arr = JSONObject(mine(q, page)).optJSONArray("items") ?: return out
            for (i in 0 until arr.length()) {
                val u = arr.optJSONObject(i)?.optString("u").orEmpty()
                if (u.startsWith("http")) out.add(u)
            }
        } catch (_: Throwable) {}
        return out
    }

    private fun waitList(fu: Pair<Long, java.util.concurrent.Future<List<JSONObject>>>, start: Long): List<JSONObject> =
        try { fu.second.get(maxOf(1L, start + fu.first - System.currentTimeMillis()), java.util.concurrent.TimeUnit.MILLISECONDS) }
        catch (_: Throwable) { fu.second.cancel(true); emptyList<JSONObject>() }

    private fun roundRobin(lists: List<List<JSONObject>>): List<JSONObject> {
        val out = ArrayList<JSONObject>()
        var i = 0
        while (lists.any { i < it.size }) {
            for (l in lists) if (i < l.size) out.add(l[i])
            i++
        }
        return out
    }

    /** type = "images" or "videos". Several sources are read at the same time and mixed; their names are not shown. */
    fun media(q: String, type: String, page: Int, pages: Boolean = true): String {
        val sites = mySites
        val only = myOnly && sites.isNotEmpty()
        val key = "$type|$q|$page|" + sites.joinToString(",") + (if (only) "!" else "") + (if (pages) "" else "~")
        synchronized(mediaCache) {
            val c = mediaCache[key]
            if (c != null && System.currentTimeMillis() - c.first < 300000L) return c.second
        }
        val general: List<Pair<Long, () -> List<JSONObject>>> =
            if (type == "images" && !only) listOf(
                Pair(12000L, { ddgImages(q, page) }), Pair(12000L, { bingImages(q, page) })
            ) else emptyList()   // videos tab: only videos found inside the pages of the All and Images results
        val mine: List<Pair<Long, () -> List<JSONObject>>> =
            if (type == "images") sites.map { d -> Pair(if (variants(q).isEmpty()) 12000L else 20000L, { (listOf(q) + variants(q)).flatMap { qq -> bingImages("$qq site:$d", page).take(10) } }) } else emptyList()
        val start = System.currentTimeMillis()
        fun submitAll(jobs: List<Pair<Long, () -> List<JSONObject>>>) = jobs.map { jb ->
            Pair(jb.first, pool.submit(java.util.concurrent.Callable<List<JSONObject>> { try { jb.second() } catch (_: Throwable) { emptyList() } }))
        }
        val sFut = submitAll(mine)
        // pictures inside the pages found on the person's own websites (same pages the All tab shows)
        val sPages = if (type == "images" && pages && sites.isNotEmpty()) listOf(
            Pair(20000L, scrapePool.submit(java.util.concurrent.Callable<List<JSONObject>> { try { mineImages(q, page) } catch (_: Throwable) { emptyList() } }))
        ) else emptyList()
        val gFut = submitAll(general)
        // videos found inside the websites of the "All" and "Images" tabs
        val extra = if (type == "videos") listOf(
            Pair(26000L, scrapePool.submit(java.util.concurrent.Callable<List<JSONObject>> { try { pageVideos(q, page) } catch (_: Throwable) { emptyList() } }))
        ) else emptyList()
        val sLists = (sPages + sFut).map { waitList(it, start) }
        val gLists = (extra + gFut).map { waitList(it, start) }
        // the person's own websites come first, then the rest (one from each source in turn)
        val all = roundRobin(sLists) + roundRobin(gLists)
        val seen = HashSet<String>()
        val seenThumb = HashSet<String>()
        val seenTitle = HashSet<String>()
        val mixed = ArrayList<JSONObject>()
        for (o in all) {
            var keep = seen.add(o.optString("k"))
            if (keep && type == "videos") {
                val a = seenThumb.add(o.optString("i").substringBefore('?'))
                val b = seenTitle.add(vHost(o.optString("u")) + "|" + o.optString("t").lowercase().trim())
                keep = a && b
            }
            if (keep) mixed.add(o)
        }
        val arr = JSONArray()
        val ordered = if (wantsBoost(q)) mixed.filter { titleBoost(it.optString("t")) } + mixed.filter { !titleBoost(it.optString("t")) } else mixed
        for (o in (if (type == "videos") spread(ordered) else ordered)) arr.put(o)
        val body = JSONObject().put("items", arr).toString()
        if (arr.length() > 0) synchronized(mediaCache) { mediaCache[key] = Pair(System.currentTimeMillis(), body) }
        return body
    }

    /** Same page with small differences (www, trailing slash, tracking words) counts as one link. */
    private fun norm(u: String): String {
        return try {
            val uri = android.net.Uri.parse(u)
            val host = (uri.host ?: "").lowercase().removePrefix("www.")
            val path = (uri.path ?: "").trimEnd('/')
            val q = (uri.queryParameterNames ?: emptySet<String>())
                .filter { !it.startsWith("utm_") && it != "fbclid" && it != "gclid" && it != "ref" }
                .sorted().joinToString("&") { it + "=" + (uri.getQueryParameter(it) ?: "") }
            host + path + (if (q.isEmpty()) "" else "?$q")
        } catch (_: Throwable) { u }
    }

    private fun item(g: Group): JSONObject {
        val o = JSONObject()
        o.put("t", g.title)
        o.put("u", g.url)
        o.put("s", g.snip)
        o.put("k", norm(g.url))
        val arr = JSONArray()
        for (n in g.engines) arr.put(n)
        o.put("e", arr)
        return o
    }

    private fun cached(key: String): List<Out>? = synchronized(outsCache) {
        val c = outsCache[key]
        if (c != null && System.currentTimeMillis() - c.first < 300000L) c.second else null
    }

    private fun runEngs(list: List<Eng>, q: String, page: Int, ms: Long): List<Out> {
        val futures = list.map { e -> pool.submit(java.util.concurrent.Callable<Out> { fetch(e, q, page) }) }
        val deadline = System.currentTimeMillis() + ms
        return futures.mapIndexed { i, f ->
            try {
                f.get(maxOf(1L, deadline - System.currentTimeMillis()), java.util.concurrent.TimeUnit.MILLISECONDS)
            } catch (t: Throwable) {
                f.cancel(true)
                Out(list[i], false, "slow", emptyList())
            }
        }
    }

    /** set = "fast" (read directly) or "slow" (hidden browser). The answer always includes the other group too if it is already known. */
    private fun groupOf(e: Eng): String = if (!e.slow) "fast" else if (e.name == "Startpage") "late" else "slow"

    fun run(q: String, page: Int, set: String): String {
        val own = engs.filter { groupOf(it) == set }
        val ms = if (set == "fast") 8000L else if (set == "late") 14000L else 12000L
        val mine = cached("$q|$page|$set") ?: runEngs(own, q, page, ms).also { o ->
            if (o.any { it.ok }) synchronized(outsCache) { outsCache["$q|$page|$set"] = Pair(System.currentTimeMillis(), o) }
        }
        val other = listOf("fast", "slow", "late").filter { it != set }.flatMap { cached("$q|$page|$it") ?: emptyList() }
        val all = mine + other
        return merge(engs.mapNotNull { e -> all.firstOrNull { it.eng === e } }, q)
    }

    private val BOOST = listOf("uncensored leak", "uncensored", "uncensor", "decensored", "decensor", "reducing mosaic")
    private fun wantsBoost(q: String): Boolean { val l = q.lowercase(); return BOOST.any { l.contains(it) } }
    private fun titleBoost(t: String): Boolean { val l = t.lowercase(); return BOOST.any { l.contains(it) } }

    /** When one of the special keywords is searched, the same search is also made with the other keywords. */
    private fun variants(q: String): List<String> {
        if (!wantsBoost(q)) return emptyList()
        var base = q
        for (k in BOOST) base = base.replace(Regex(Regex.escape(k) + "\\w*", RegexOption.IGNORE_CASE), " ")
        base = base.replace(Regex("\\s+"), " ").trim()
        return listOf("uncensored", "decensored", "reducing mosaic", "uncensor leak")
            .map { (base + " " + it).trim() }
            .filter { !it.equals(q.trim(), ignoreCase = true) }
    }

    private fun merge(outs: List<Out>, q: String = ""): String {
        val groups = LinkedHashMap<String, Group>()
        outs.forEachIndexed { idx, o ->
            for (h in o.hits) {
                val k = norm(h.url)
                val g = groups[k]
                if (g == null) {
                    val ng = Group(h.title, h.url, h.snip, h.rank, idx)
                    ng.engines.add(o.eng.name)
                    groups[k] = ng
                } else if (g.engines.add(o.eng.name)) {
                    g.count++
                    g.rankSum += h.rank
                    if (h.snip.length > g.snip.length) g.snip = h.snip
                }
            }
        }
        val all = groups.values.toList()
        val common0 = all.filter { it.engines.size >= 2 }
            .sortedWith(compareBy<Group>({ -it.engines.size }, { it.rankSum.toDouble() / it.count }))
        val single0 = all.filter { it.engines.size < 2 }
            .sortedWith(compareBy<Group>({ it.rankSum }, { it.engIdx }))
        val boost = wantsBoost(q)
        val top = if (boost) (common0 + single0).filter { titleBoost(it.title) } else emptyList()
        val common = if (boost) common0.filter { !titleBoost(it.title) } else common0
        val single = if (boost) single0.filter { !titleBoost(it.title) } else single0

        val root = JSONObject()
        val ea = JSONArray()
        for (o in outs) {
            val x = JSONObject()
            x.put("n", o.eng.name)
            x.put("ok", o.ok)
            x.put("c", o.hits.size)
            x.put("e", o.err)
            ea.put(x)
        }
        root.put("engines", ea)
        val ta = JSONArray()
        for (g in top) ta.put(item(g))
        root.put("top", ta)
        val ca = JSONArray()
        for (g in common) ca.put(item(g))
        root.put("common", ca)
        val sa = JSONArray()
        for (g in single) sa.put(item(g))
        root.put("single", sa)
        return root.toString()
    }
}
