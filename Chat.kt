package com.onair.tv

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.api.signin.GoogleSignIn
import com.google.android.gms.auth.api.signin.GoogleSignInOptions
import com.google.android.gms.common.api.ApiException
import com.google.firebase.FirebaseApp
import com.google.firebase.appcheck.FirebaseAppCheck
import com.google.firebase.appcheck.playintegrity.PlayIntegrityAppCheckProviderFactory
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseUser
import com.google.firebase.auth.GoogleAuthProvider
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.google.firebase.firestore.Query
import com.google.firebase.firestore.Source
import com.google.android.gms.tasks.Tasks
import io.flutter.plugin.common.MethodChannel

/** Login and community chat. Same Firebase project and document format as the old app. */
class Chat(private val activity: Activity, private val channel: MethodChannel) {
    private val admins = setOf("its.ruposhh@gmail.com", "tausif01729@gmail.com")
    private var reg: ListenerRegistration? = null
    private var pollReg: ListenerRegistration? = null
    private var pinReg: ListenerRegistration? = null
    private var banReg: ListenerRegistration? = null
    private var sharedReg: ListenerRegistration? = null
    private var hidesReg: ListenerRegistration? = null
    private var warned = false // config-missing error shown once, not per call
    private val db get() = FirebaseFirestore.getInstance()
    private val auth get() = FirebaseAuth.getInstance()
    private val prefs get() = activity.getSharedPreferences("onair", Context.MODE_PRIVATE)

    /** True only when the google-services plugin generated its resources. */
    private fun hasConfig(): Boolean =
        activity.resources.getIdentifier(
            "google_app_id", "string", activity.packageName) != 0

    private var appCheckOn = false

    /** Proves to Firebase and the Worker that requests come from this app. */
    private fun appCheck() {
        if (appCheckOn || !hasConfig()) return
        try {
            if (FirebaseApp.getApps(activity).isEmpty()) FirebaseApp.initializeApp(activity)
            FirebaseAppCheck.getInstance().installAppCheckProviderFactory(
                PlayIntegrityAppCheckProviderFactory.getInstance())
            appCheckOn = true
        } catch (_: Exception) { }
    }

    fun appCheckToken(result: MethodChannel.Result) {
        appCheck()
        if (!appCheckOn) return reply(result, null)
        FirebaseAppCheck.getInstance().getAppCheckToken(false)
            .addOnSuccessListener { reply(result, it.token) }
            .addOnFailureListener { reply(result, null) }
    }

    fun init() {
        appCheck()
        // No keys in code or repo: config comes only from a
        // google-services.json that Ruposh supplies at build time
        // (GitHub secret -> android/app/google-services.json) plus
        // the com.google.gms.google-services Gradle plugin, which
        // generates the google_app_id / default_web_client_id
        // resources checked here. A build whose workflow/secret did
        // not supply them stays honestly off (not_configured);
        // committing the json would put Firebase identifiers in
        // the repo. Removing the
        // Firebase libraries instead is not an option while this
        // file imports them (community/My Shows/update would go).
        if (FirebaseApp.getApps(activity).isNotEmpty()) { warned = false; return }
        if (!hasConfig()) {
            if (!warned) {
                warned = true
                error("Chat এখন চালু নেই (Firebase config নেই)")
            }
            return
        }
        try {
            if (FirebaseApp.initializeApp(activity) == null && !warned) {
                warned = true
                error("Chat এখন চালু নেই (Firebase config নেই)")
            }
        } catch (e: Exception) {
            if (!warned) {
                warned = true
                error("Chat এখন চালু নেই (Firebase config নেই)")
            }
        }
    }

    private fun google() = GoogleSignIn.getClient(activity,
        GoogleSignInOptions.Builder(GoogleSignInOptions.DEFAULT_SIGN_IN)
            .apply {
                val id = activity.resources.getIdentifier(
                    "default_web_client_id", "string", activity.packageName)
                if (id != 0) requestIdToken(activity.getString(id))
            }
            .requestEmail().build())

    // Admin is ONLY these two emails (Ruposh 2026-12-24): signed in,
    // email verified, exact allowlist match (trim + case-insensitive).
    // Every other signed-in user and every guest is not admin. Dart
    // re-checks the same allowlist (bridge.dart adminEmails).
    private fun isAdmin(u: FirebaseUser) = u.isEmailVerified &&
        u.email?.trim()?.lowercase() in admins

    private fun isGold(u: FirebaseUser) = u.isEmailVerified &&
        u.email?.trim()?.lowercase() == "tausif01729@gmail.com"

    /** Exactly which build-time config piece is missing, or null.
     *  Surfaced to Dart so the login dialog names it instead of a
     *  bare "not available": google_app_id missing = the
     *  google-services plugin/json never landed in the build (stale
     *  workflow or missing GOOGLE_SERVICES_JSON secret);
     *  default_web_client_id missing = json has no web OAuth client
     *  for this package, so no ID token can be requested. */
    private fun missingConfig(): String? = when {
        !hasConfig() -> "missing:google_app_id"
        activity.resources.getIdentifier(
            "default_web_client_id", "string", activity.packageName) == 0 ->
            "missing:default_web_client_id"
        else -> null
    }

    /** Google sign-in can really run: Firebase config resources and
     *  the web client id the ID token is requested for both exist. */
    private fun configured(): Boolean = missingConfig() == null

    /** For the Flutter admin gate: verified admin only, else false.
     *  No init() error push here: this is polled at startup and a
     *  config-missing toast on every launch is noise; the sign-in
     *  flow itself reports not_configured honestly. */
    fun adminVerified(): Boolean {
        if (!hasConfig()) return false
        init()
        if (FirebaseApp.getApps(activity).isEmpty()) return false
        val u = auth.currentUser ?: return false
        return isAdmin(u)
    }

    /** Full native user state for Dart account reconciliation:
     *  {configured, user, admin, email, name, uid}. Dart decides
     *  what it means (guest + native user = stale session, admin
     *  stays off; google + no user = downgrade to login). */
    fun userState(): Map<String, Any?> {
        if (hasConfig()) init()
        val u = if (FirebaseApp.getApps(activity).isEmpty()) null
            else auth.currentUser
        return mapOf(
            "configured" to configured(),
            "user" to (u != null),
            "admin" to (u != null && isAdmin(u)),
            "email" to (u?.email ?: ""),
            "emailVerified" to (u?.isEmailVerified == true),
            "photo" to (u?.photoUrl?.toString() ?: ""),
            "name" to (u?.let { name(it) } ?: ""),
            "uid" to (u?.uid ?: ""))
    }

    private fun name(u: FirebaseUser) =
        // getString ClassCasts on a wrong-typed stored value.
        ((try { prefs.getString("name_" + u.uid, null) }
          catch (_: Exception) { null })?.takeIf { it.isNotBlank() }
            ?: u.displayName?.takeIf { it.isNotBlank() }
            ?: u.email?.substringBefore('@')?.takeIf { it.isNotBlank() }
            ?: "User").take(40)

    // Late Firestore/Auth callbacks can land after the engine
    // detached (activity destroyed): invokeMethod/reply then throw
    // on the callback thread and crash a closing app.
    private fun invoke(method: String, arg: Any?) {
        try { channel.invokeMethod(method, arg) } catch (_: Exception) { }
    }
    private fun reply(result: MethodChannel.Result, value: Any?) {
        try { result.success(value) } catch (_: Exception) { }
    }
    private fun replyError(result: MethodChannel.Result, code: String, msg: String?) {
        try { result.error(code, msg, null) } catch (_: Exception) { }
    }
    // Firestore document() throws synchronously on a path-like id
    // ('a/b', '.', '..'): a corrupt/other-client id crashed the tap.
    private fun docId(id: String): String? =
        id.trim().takeIf { it.isNotEmpty() && it != "." && it != ".." && '/' !in it }

    private fun error(text: String) = invoke("chatError", text)

    private fun pushUser() {
        val u = auth.currentUser
        invoke("chatUser",
            u?.let { mapOf("uid" to it.uid, "name" to name(it),
                "email" to (it.email ?: ""), "admin" to isAdmin(it),
                "emailVerified" to it.isEmailVerified,
                "photo" to (it.photoUrl?.toString() ?: "")) })
    }

    private fun ready(): Boolean {
        init()
        return FirebaseApp.getApps(activity).isNotEmpty()
    }

    /** ready() without init()'s Bangla chatError push: the login
     *  flow reports a localized code+detail to Dart instead, and a
     *  config-missing toast behind the login dialog is noise. */
    private fun readyQuiet(): Boolean {
        if (FirebaseApp.getApps(activity).isEmpty() && hasConfig()) {
            try { FirebaseApp.initializeApp(activity) } catch (_: Exception) { }
        }
        return FirebaseApp.getApps(activity).isNotEmpty()
    }

    fun start() {
        if (!ready()) return
        pushUser()
        stop()
        try {
        reg = db.collection("chat").orderBy("ts", Query.Direction.DESCENDING).limit(150)
            .addSnapshotListener { snap, e ->
                if (e != null) { error("Chat আনা গেল না: ${e.code}"); return@addSnapshotListener }
                // Safe casts, not getString/getBoolean/getTimestamp:
                // one doc written by another client with a wrong-typed
                // field threw inside the listener and crashed chat.
                invoke("chatMessages", snap?.documents?.map { d ->
                    mapOf("id" to d.id, "uid" to (d.get("uid") as? String),
                        "name" to (d.get("name") as? String),
                        "text" to (d.get("text") as? String),
                        "del" to (d.get("del") as? Boolean == true),
                        "ts" to ((d.get("ts") as? com.google.firebase.Timestamp)
                            ?.toDate()?.time ?: 0L))
                } ?: emptyList<Any>())
            }
        // Polls + pins: everybody reads (old app collections).
        try {
            pollReg = db.collection("polls")
                .orderBy("ts", Query.Direction.DESCENDING).limit(40)
                .addSnapshotListener { snap, e ->
                    if (e != null || snap == null) return@addSnapshotListener
                    val out = HashMap<String, Any>()
                    for (d in snap.documents) {
                        val opts = (d.get("opts") as? List<*>)
                            ?.filterIsInstance<String>() ?: emptyList()
                        val votes = HashMap<String, Any>()
                        (d.get("votes") as? Map<*, *>)?.forEach { (k, v) ->
                            if (k is String && v is Number) votes[k] = v.toInt()
                        }
                        out[d.id] = mapOf("q" to ((d.get("q") as? String) ?: ""),
                            "opts" to opts, "votes" to votes)
                    }
                    invoke("chatPolls", out)
                }
            pinReg = db.collection("pins")
                .orderBy("at", Query.Direction.DESCENDING).limit(10)
                .addSnapshotListener { snap, e ->
                    if (e != null || snap == null) return@addSnapshotListener
                    invoke("chatPins", snap.documents.map { d ->
                        mapOf("id" to d.id,
                            "name" to ((d.get("name") as? String) ?: ""),
                            "text" to ((d.get("text") as? String) ?: ""))
                    })
                }
            // Own ban record only.
            auth.currentUser?.let { u ->
                banReg = db.collection("bans").document(u.uid)
                    .addSnapshotListener { snap, e ->
                        if (e != null) return@addSnapshotListener
                        val until = (snap?.get("until")
                            as? com.google.firebase.Timestamp)
                            ?.toDate()?.time ?: 0L
                        invoke("chatBan", mapOf("until" to until,
                            "block" to (snap?.get("block") as? Boolean == true)))
                    }
            }
        } catch (_: Exception) { }
        } catch (e: Exception) { error("Chat আনা গেল না") }
    }

    fun stop() {
        for (r in listOf(reg, pollReg, pinReg, banReg)) {
            try { r?.remove() } catch (_: Exception) { }
        }
        reg = null; pollReg = null; pinReg = null; banReg = null
    }

    /** Admin only: poll doc + "[poll]<id>" chat message, one batch. */
    fun poll(question: String, optionsJson: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "poll", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "poll", "admin only")
        try {
            val arr = org.json.JSONArray(optionsJson)
            val opts = ArrayList<String>()
            for (i in 0 until arr.length()) {
                val o = arr.optString(i).trim().take(80)
                if (o.isNotEmpty()) opts.add(o)
            }
            val q = question.trim().take(200)
            if (q.isEmpty() || opts.size < 2 || opts.size > 6)
                return replyError(result, "poll", "bad poll")
            val pr = db.collection("polls").document()
            val cr = db.collection("chat").document()
            val b = db.batch()
            b.set(pr, hashMapOf<String, Any>("q" to q, "opts" to opts,
                "votes" to HashMap<String, Any>(), "by" to u.uid,
                "ts" to FieldValue.serverTimestamp()))
            b.set(cr, hashMapOf<String, Any>("uid" to u.uid,
                "name" to name(u), "text" to "[poll]" + pr.id,
                "adm" to true,
                "gold" to isGold(u),
                "ts" to FieldValue.serverTimestamp()))
            b.commit()
                .addOnSuccessListener { reply(result, pr.id) }
                .addOnFailureListener { replyError(result, "poll", it.message) }
        } catch (e: Exception) { replyError(result, "poll", e.message) }
    }

    fun pollVote(rawId: String, index: Int, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "poll", "Firebase config নেই")
        val u = auth.currentUser
            ?: return replyError(result, "poll", "sign in first")
        val id = docId(rawId) ?: return replyError(result, "poll", "bad id")
        if (index < 0 || index > 5)
            return replyError(result, "poll", "bad index")
        try {
            db.collection("polls").document(id)
                .update(com.google.firebase.firestore.FieldPath.of("votes", u.uid), index)
                .addOnSuccessListener { reply(result, null) }
                .addOnFailureListener { replyError(result, "poll", it.message) }
        } catch (e: Exception) { replyError(result, "poll", e.message) }
    }

    /** Admin only pin/unpin (pins/{messageId}). */
    fun pin(rawId: String, name: String, text: String, on: Boolean,
            result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "pin", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "pin", "admin only")
        val id = docId(rawId) ?: return replyError(result, "pin", "bad id")
        try {
            val ref = db.collection("pins").document(id)
            val task = if (on) ref.set(hashMapOf<String, Any>(
                "mid" to id, "name" to name.take(40), "text" to text.take(80),
                "by" to u.uid, "at" to FieldValue.serverTimestamp()))
            else ref.delete()
            task.addOnSuccessListener { reply(result, null) }
                .addOnFailureListener { replyError(result, "pin", it.message) }
        } catch (e: Exception) { replyError(result, "pin", e.message) }
    }

    /** Admin only. minutes > 0 timeout, -1 block, 0 unblock. */
    fun ban(rawUid: String, name: String, minutes: Int,
            result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "ban", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "ban", "admin only")
        val uid = docId(rawUid) ?: return replyError(result, "ban", "bad uid")
        if (uid == u.uid) return replyError(result, "ban", "cannot ban self")
        try {
            val ref = db.collection("bans").document(uid)
            if (minutes == 0) {
                ref.delete()
                    .addOnSuccessListener { reply(result, null) }
                    .addOnFailureListener { replyError(result, "ban", it.message) }
            } else {
                val until = if (minutes < 0) java.util.Date(4102444800000L)
                    else java.util.Date(
                        System.currentTimeMillis() + minutes * 60_000L)
                ref.set(hashMapOf<String, Any>(
                    "name" to name.take(40),
                    "until" to com.google.firebase.Timestamp(until),
                    "block" to (minutes < 0), "by" to u.uid,
                    "ts" to FieldValue.serverTimestamp()))
                    .addOnSuccessListener { reply(result, null) }
                    .addOnFailureListener { replyError(result, "ban", it.message) }
            }
        } catch (e: Exception) { replyError(result, "ban", e.message) }
    }

    // ---- sharedSites / hides: guest read, admin write (old app) ----
    fun sharedSitesStart() {
        if (sharedReg != null || !ready()) return
        try {
            sharedReg = db.collection("sharedSites")
                .addSnapshotListener { snap, e ->
                    if (e != null) {
                        try { sharedReg?.remove() } catch (_: Exception) { }
                        sharedReg = null
                        return@addSnapshotListener
                    }
                    if (snap == null) return@addSnapshotListener
                    // Empty cache answer must not wipe the saved list.
                    if (snap.metadata.isFromCache && snap.isEmpty)
                        return@addSnapshotListener
                    invoke("sharedSitesPush", snap.documents.mapNotNull { d ->
                        val url = d.get("url") as? String ?: return@mapNotNull null
                        // Tag travels inside name after U+2063 (old app).
                        val rawName = (d.get("name") as? String) ?: ""
                        val parts = rawName.split("\u2063")
                        mapOf("id" to d.id, "name" to parts[0], "url" to url,
                            "ad" to (d.get("ad") as? Boolean == true),
                            "tag" to if (parts.size > 1) parts[1]
                                else (d.get("tag") as? String) ?: "")
                    })
                }
        } catch (_: Exception) { }
    }

    fun sharedSitesAdd(json: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "shared", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "shared", "admin only")
        try {
            val arr = org.json.JSONArray(json)
            val batch = db.batch()
            var n = 0
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val raw = o.optString("url").trim()
                if (!(raw.startsWith("http://") ||
                        raw.startsWith("https://")) || raw.length > 200) continue
                val uri = android.net.Uri.parse(raw)
                val host = uri.authority ?: continue
                // Keep path/query: a site under /path must not
                // collapse to its bare root for everyone (bug 4).
                // Fragment is dropped (never sent to a server).
                val origin = raw.substringBefore('#')
                var nm = o.optString("name").trim().take(35)
                if (nm.isEmpty()) nm = host.removePrefix("www.").take(35)
                val tg = o.optString("tag")
                    .filter { it in "maxjdw" }.take(6)
                if (tg.isNotEmpty()) nm += "\u2063" + tg
                val id = java.security.MessageDigest.getInstance("SHA-1")
                    .digest(origin.lowercase().toByteArray())
                    .joinToString("") { "%02x".format(it) }.take(20)
                batch.set(db.collection("sharedSites").document(id),
                    hashMapOf<String, Any>("name" to nm, "url" to origin,
                        "by" to u.uid, "ad" to o.optBoolean("ad", false),
                        "at" to FieldValue.serverTimestamp()))
                if (++n >= 400) break
            }
            if (n == 0) return replyError(result, "shared", "nothing to add")
            batch.commit()
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { replyError(result, "shared", it.message) }
        } catch (e: Exception) { replyError(result, "shared", e.message) }
    }

    fun sharedSitesDel(rawId: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "shared", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "shared", "admin only")
        val id = docId(rawId) ?: return replyError(result, "shared", "bad id")
        try {
            db.collection("sharedSites").document(id).delete()
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { replyError(result, "shared", it.message) }
        } catch (e: Exception) { replyError(result, "shared", e.message) }
    }

    fun hidesStart() {
        if (hidesReg != null || !ready()) return
        try {
            hidesReg = db.collection("hides")
                .addSnapshotListener { snap, e ->
                    if (e != null) {
                        try { hidesReg?.remove() } catch (_: Exception) { }
                        hidesReg = null
                        return@addSnapshotListener
                    }
                    if (snap == null) return@addSnapshotListener
                    if (snap.metadata.isFromCache && snap.isEmpty)
                        return@addSnapshotListener
                    invoke("hidesPush", snap.documents.mapNotNull { d ->
                        val k = d.get("k") as? String ?: return@mapNotNull null
                        mapOf("k" to k,
                            "m" to ((d.get("m") as? String) ?: "hide"),
                            "e" to ((d.get("e") as? Number)?.toLong() ?: 0L),
                            "sn" to ((d.get("sn") as? Number)?.toLong() ?: 1L))
                    })
                }
        } catch (_: Exception) { }
    }

    private fun hidesId(k: String): String =
        java.security.MessageDigest.getInstance("SHA-1")
            .digest(k.toByteArray())
            .joinToString("") { "%02x".format(it) }.take(24)

    fun hidesSet(json: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "hides", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "hides", "admin only")
        try {
            val arr = org.json.JSONArray(json)
            val batch = db.batch()
            var n = 0
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val k = o.optString("k").trim()
                if (!(k.startsWith("http://") ||
                        k.startsWith("https://")) || k.length > 400) continue
                val m = if (o.optString("m") == "num") "num" else "hide"
                val data = hashMapOf<String, Any>("k" to k, "m" to m,
                    "by" to u.uid, "at" to FieldValue.serverTimestamp())
                if (m == "num") {
                    data["e"] = o.optLong("e", 0L).coerceIn(0L, 9999L)
                    data["sn"] = o.optLong("sn", 1L).coerceIn(1L, 99L)
                }
                batch.set(db.collection("hides").document(hidesId(k)), data)
                if (++n >= 400) break
            }
            if (n == 0) return replyError(result, "hides", "nothing to set")
            batch.commit()
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { replyError(result, "hides", it.message) }
        } catch (e: Exception) { replyError(result, "hides", e.message) }
    }

    fun hidesDel(json: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "hides", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "hides", "admin only")
        try {
            val arr = org.json.JSONArray(json)
            val batch = db.batch()
            var n = 0
            for (i in 0 until arr.length()) {
                val k = arr.optString(i).trim()
                if (!(k.startsWith("http://") ||
                        k.startsWith("https://")) || k.length > 400) continue
                batch.delete(db.collection("hides").document(hidesId(k)))
                if (++n >= 400) break
            }
            if (n == 0) return replyError(result, "hides", "nothing to delete")
            batch.commit()
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { replyError(result, "hides", it.message) }
        } catch (e: Exception) { replyError(result, "hides", e.message) }
    }

    // ---- appStats: guest writes own install record, admin reads ----
    fun appStatsPing(json: String) {
        if (!ready()) return
        try {
            val o = org.json.JSONObject(json)
            val id = o.optString("id")
            if (!Regex("^[A-Za-z0-9]{12,40}$").matches(id)) return
            val m = hashMapOf<String, Any>(
                "last" to FieldValue.serverTimestamp())
            val sess = o.optLong("sess", 0L).coerceIn(0L, 5L)
            if (sess > 0) m["sess"] = FieldValue.increment(sess)
            val secs = o.optLong("secs", 0L).coerceIn(0L, 7200L)
            if (secs > 0) m["secs"] = FieldValue.increment(secs)
            if (o.optBoolean("first", false))
                m["first"] = FieldValue.serverTimestamp()
            db.collection("appStats").document(id)
                .set(m, com.google.firebase.firestore.SetOptions.merge())
        } catch (_: Exception) { }
    }

    fun appStatsLoad(result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "stats", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "stats", "admin only")
        try {
            db.collection("appStats").limit(3000).get()
                .addOnSuccessListener { snap ->
                    reply(result, snap.documents.map { d ->
                        mapOf(
                            "secs" to ((d.get("secs") as? Number)?.toLong() ?: 0L),
                            "sess" to ((d.get("sess") as? Number)?.toLong() ?: 0L),
                            "first" to ((d.get("first")
                                as? com.google.firebase.Timestamp)
                                ?.toDate()?.time ?: 0L),
                            "last" to ((d.get("last")
                                as? com.google.firebase.Timestamp)
                                ?.toDate()?.time ?: 0L))
                    })
                }
                .addOnFailureListener { replyError(result, "stats", it.message) }
        } catch (e: Exception) { replyError(result, "stats", e.message) }
    }

    // ---- adultPins/{uid}: own PIN hash + recovery, owner only ----
    // Ruposh 2026-12-25: PIN set once per email survives a data
    // clear + same-email login. Only salted hashes cross the
    // channel (Dart AdultGate v1:salt:hash); plain PIN/answer
    // never reach native or Firestore. Doc id is the live
    // Firebase uid, never a Dart-supplied id, so one user cannot
    // read/write another's PIN. Firestore rules must allow
    // adultPins/{uid} read/write only when request.auth.uid==uid.
    private val pinHashRe = Regex("^v1:[0-9a-f]{32}:[0-9a-f]{64}$")

    // TRI-STATE (must-fix): state=found|none|error. Only a
    // definitive "doc does not exist" is none; not-ready, no
    // native user (Dart signed in), a corrupt doc, and every
    // failure are error -- Dart must not set-new or upload on
    // error, or a load failure bypasses/overwrites the PIN.
    fun adultPinLoad(result: MethodChannel.Result) {
        if (!readyQuiet())
            return reply(result, mapOf("state" to "error"))
        val u = auth.currentUser
            ?: return reply(result, mapOf("state" to "error"))
        try {
            db.collection("adultPins").document(u.uid).get()
                .addOnSuccessListener { d ->
                    val hash = d.get("pinHash") as? String ?: ""
                    if (!d.exists()) {
                        reply(result, mapOf("state" to "none"))
                    } else if (!pinHashRe.matches(hash)) {
                        reply(result, mapOf("state" to "error"))
                    } else {
                        reply(result, mapOf(
                            "state" to "found",
                            "found" to true,
                            "pinHash" to hash,
                            "recoveryQ" to ((d.get("recoveryQ") as? String)
                                ?.take(200) ?: ""),
                            "recoveryAHash" to
                                ((d.get("recoveryAHash") as? String)
                                    ?.take(128) ?: "")))
                    }
                }
                .addOnFailureListener {
                    replyError(result, "adultPin", it.message)
                }
        } catch (e: Exception) { replyError(result, "adultPin", e.message) }
    }

    fun adultPinSave(json: String, result: MethodChannel.Result) {
        if (!readyQuiet()) return reply(result, false)
        val u = auth.currentUser ?: return reply(result, false)
        try {
            val o = org.json.JSONObject(json)
            val hash = o.optString("pinHash")
            val q = o.optString("recoveryQ").trim().take(200)
            val a = o.optString("recoveryAHash").trim().take(128)
            // Recovery hash must be the salted v1 form too: a
            // legacy unsalted FNV answer hash never uploads.
            if (!pinHashRe.matches(hash) || q.isEmpty() ||
                !pinHashRe.matches(a))
                return reply(result, false)
            db.collection("adultPins").document(u.uid).set(hashMapOf<String, Any>(
                "pinHash" to hash,
                "recoveryQ" to q,
                "recoveryAHash" to a,
                "updatedAt" to FieldValue.serverTimestamp()))
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { reply(result, false) }
        } catch (_: Exception) { reply(result, false) }
    }

    // ---- exclusiveMarks/{uid}: follow/like/save by email ----
    // Ruposh 2026-12-27 part 3: followed/liked/saved handle lists
    // live in Firestore under the live Firebase uid (email stored
    // for identification), so app-data clear + same-email login
    // restores them. Guest has no native user: load=guest,
    // save=false -- guests cannot follow. Rules must allow
    // exclusiveMarks/{uid} read/write only when
    // request.auth.uid==uid (same shape as adultPins).
    fun exclusiveMarksLoad(result: MethodChannel.Result) {
        if (!readyQuiet())
            return reply(result, mapOf("state" to "error"))
        val u = auth.currentUser
            ?: return reply(result, mapOf("state" to "guest"))
        try {
            db.collection("exclusiveMarks").document(u.uid).get()
                .addOnSuccessListener { d ->
                    if (!d.exists()) {
                        reply(result, mapOf("state" to "none"))
                    } else {
                        reply(result, mapOf(
                            "state" to "found",
                            "followed" to ((d.get("followed") as? String)
                                ?.take(400000) ?: "[]"),
                            "liked" to ((d.get("liked") as? String)
                                ?.take(400000) ?: "[]"),
                            "saved" to ((d.get("saved") as? String)
                                ?.take(400000) ?: "[]"),
                            "reposted" to ((d.get("reposted") as? String)
                                ?.take(400000) ?: "[]")))
                    }
                }
                .addOnFailureListener {
                    reply(result, mapOf("state" to "error"))
                }
        } catch (_: Exception) {
            reply(result, mapOf("state" to "error"))
        }
    }

    fun exclusiveMarksSave(json: String, result: MethodChannel.Result) {
        if (!readyQuiet()) return reply(result, false)
        val u = auth.currentUser ?: return reply(result, false)
        try {
            val o = org.json.JSONObject(json)
            fun arr(k: String): String {
                val a = o.optJSONArray(k) ?: return "[]"
                val out = org.json.JSONArray()
                for (i in 0 until minOf(a.length(), 20000)) {
                    val v = a.optString(i).trim().take(80)
                    if (v.isNotEmpty()) out.put(v)
                }
                return out.toString()
            }
            db.collection("exclusiveMarks").document(u.uid).set(
                hashMapOf<String, Any>(
                    "email" to (u.email ?: ""),
                    "followed" to arr("followed"),
                    "liked" to arr("liked"),
                    "saved" to arr("saved"),
                    "reposted" to arr("reposted"),
                    "updatedAt" to FieldValue.serverTimestamp()))
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { reply(result, false) }
        } catch (_: Exception) { reply(result, false) }
    }

    // The Dart sign-in call that is waiting for the picker/Firebase
    // result. Replied exactly once with {ok, code, ...userState};
    // code is ok|cancelled|not_configured|failed|busy so Dart can
    // localize — raw native error text (Bangla) never reaches the
    // login/profile UI. Community's fire-and-forget call also lands
    // here; its result is simply ignored there, and quiet=false
    // keeps the chatError notice it has always shown.
    private var pendingSignIn: MethodChannel.Result? = null
    private var pendingQuiet = false

    private fun finishSignIn(code: String, detail: String = "") {
        val r = pendingSignIn ?: return
        pendingSignIn = null
        val quiet = pendingQuiet
        pendingQuiet = false
        if (!quiet) {
            // Community notice, unchanged wording; Dart maps the
            // Bangla text away in English/Japanese mode there.
            when (code) {
                "not_configured" ->
                    error("Login এখন চালু নেই (Firebase config নেই)")
                "failed" -> error("Login হয়নি")
            }
        }
        // detail = ApiException status / Firebase error code on
        // failure, so the phone shows WHY (10 = SHA-1/package
        // mismatch in Firebase, 12500 = Play services sign-in
        // failure, 7 = network) instead of a bare 'failed'.
        reply(r, userState() + mapOf("ok" to (code == "ok"),
            "code" to code, "detail" to detail))
    }

    fun signIn(result: MethodChannel.Result, quiet: Boolean) {
        if (pendingSignIn != null) {
            reply(result, userState() +
                mapOf("ok" to false, "code" to "busy"))
            return
        }
        pendingSignIn = result
        pendingQuiet = quiet
        // Without google-services config / default_web_client_id the
        // sign-in returns no ID token and login silently does
        // nothing; report not_configured instead of a dead picker.
        val missing = missingConfig()
        if (missing != null) {
            finishSignIn("not_configured", missing)
            return
        }
        if (!readyQuiet()) {
            finishSignIn("not_configured", "missing:firebase_init")
            return
        }
        val c = google()
        c.signOut().addOnCompleteListener {
            // Sign-out can complete after the activity finished:
            // launching the picker then is a dead/crashing start.
            if (activity.isFinishing || activity.isDestroyed) {
                finishSignIn("failed")
                return@addOnCompleteListener
            }
            try {
                activity.startActivityForResult(c.signInIntent, REQUEST)
            } catch (e: Exception) {
                finishSignIn("failed")
            }
        }
    }

    /** Dart gave up waiting (timeout) or the engine is being
     *  replaced: release the pending result instead of leaving
     *  every later tap answering "busy" for the process lifetime. */
    fun cancelSignIn() {
        if (pendingSignIn != null) finishSignIn("cancelled")
    }

    fun onResult(data: Intent?, resultCode: Int) {
        // Picker backed out with no intent at all: a clean cancel,
        // not a failed:<exception> the user did nothing to cause.
        if (data == null && resultCode != Activity.RESULT_OK) {
            finishSignIn("cancelled")
            return
        }
        if (!readyQuiet()) {
            finishSignIn("not_configured",
                missingConfig() ?: "missing:firebase_init")
            return
        }
        try {
            val token = GoogleSignIn.getSignedInAccountFromIntent(data)
                .getResult(ApiException::class.java).idToken
            if (token.isNullOrEmpty()) {
                // Picker succeeded but no ID token came back: the
                // web client id the token was requested for does not
                // match this app in Firebase (package/SHA-1/web
                // client), named so it is diagnosable from the phone.
                finishSignIn("not_configured", "no_id_token")
                return
            }
            auth.signInWithCredential(GoogleAuthProvider.getCredential(token, null))
                .addOnSuccessListener {
                    start()
                    pushUser()
                    finishSignIn("ok")
                }
                .addOnFailureListener { e ->
                    val code = (e as? com.google.firebase.auth
                        .FirebaseAuthException)?.errorCode
                        ?: e.javaClass.simpleName
                    finishSignIn("failed", "firebase:$code")
                }
        } catch (e: ApiException) {
            // 12501 = user cancelled the picker: no error anywhere.
            if (e.statusCode == 12501) finishSignIn("cancelled")
            else finishSignIn("failed", "google:${e.statusCode}")
        } catch (e: Exception) {
            // Null/corrupt result intent throws non-Api exceptions.
            finishSignIn("failed", e.javaClass.simpleName)
        }
    }

    fun signOut() {
        // No ready()/init() here: guest choice and clear-all sign
        // out even on a build without Firebase config, and must not
        // push a config-missing error for doing so. A pending
        // sign-in waiting on the picker is cancelled, not leaked.
        if (pendingSignIn != null) finishSignIn("cancelled")
        // Init first when config exists: without it FirebaseApp is
        // empty at guest-choice time and the persisted session would
        // survive the sign-out and reappear on the next init.
        if (hasConfig()) init()
        if (FirebaseApp.getApps(activity).isNotEmpty()) {
            try { auth.signOut() } catch (_: Exception) { }
            pushUser()
        }
        try { google().signOut() } catch (_: Exception) { }
    }

    /**
     * Firebase ID token for the community image upload (Worker verifies
     * it, see reports/WORKER-SPECS-C.md part 59). Null when signed out or
     * Firebase config is missing, so the upload fails honestly (401)
     * instead of crashing. The token is never logged or stored.
     */
    fun token(result: MethodChannel.Result) {
        if (!ready()) return reply(result, null)
        val u = auth.currentUser ?: return reply(result, null)
        try {
        u.getIdToken(false)
            .addOnSuccessListener { reply(result, it.token) }
            .addOnFailureListener { reply(result, null) }
        } catch (_: Exception) { reply(result, null) }
    }

    fun rename(value: String) {
        if (!ready()) return
        val u = auth.currentUser ?: return
        prefs.edit().putString("name_" + u.uid, value.trim().take(40)).apply()
        pushUser()
    }

    fun send(text: String) {
        if (!ready()) return
        val u = auth.currentUser ?: return
        val t = text.trim().take(500)
        if (t.isEmpty()) return
        try {
        db.collection("chat").add(hashMapOf("uid" to u.uid, "name" to name(u), "text" to t,
            "adm" to isAdmin(u), "gold" to isGold(u),
            "ts" to FieldValue.serverTimestamp()))
            .addOnFailureListener { error("Message যায়নি। আপনি block বা timeout থাকতে পারেন।") }
        } catch (_: Exception) { error("Message যায়নি।") }
    }

    fun report(rawId: String, result: MethodChannel.Result) {
        if (!ready()) return reply(result, false)
        val u = auth.currentUser ?: return reply(result, false)
        val id = docId(rawId) ?: return reply(result, false)
        db.collection("chat").document(id).get().addOnSuccessListener { d ->
            val owner = d.get("uid") as? String ?: return@addOnSuccessListener reply(result, false)
            db.collection("reports").document(id + "_" + u.uid).set(hashMapOf<String, Any>(
                "msg" to id, "uid" to owner, "text" to ((d.get("text") as? String) ?: ""),
                "by" to u.uid, "at" to FieldValue.serverTimestamp()))
                .addOnCompleteListener { reply(result, it.isSuccessful) }
        }.addOnFailureListener { reply(result, false) }
    }

    /** Re-checks the Google login first, then removes own data, then the account. */
    fun deleteAccount(result: MethodChannel.Result) {
        if (!ready()) return reply(result, false)
        val u = auth.currentUser ?: return reply(result, false)
        google().silentSignIn().addOnSuccessListener { acc ->
            u.reauthenticate(GoogleAuthProvider.getCredential(acc.idToken, null))
                .addOnSuccessListener {
                    u.getIdToken(true).addOnSuccessListener { wipe(u, result) }
                        .addOnFailureListener { reply(result, false) }
                }.addOnFailureListener { reply(result, false) }
        }.addOnFailureListener { reply(result, false) }
    }

    private fun wipe(u: FirebaseUser, result: MethodChannel.Result) {
        stop()
        val fail = { start(); reply(result, false) }
        db.collection("chat").whereEqualTo("uid", u.uid).get(Source.SERVER)
            .addOnSuccessListener { snap ->
                val jobs = snap.documents.chunked(200).map { part ->
                    val b = db.batch()
                    for (d in part) {
                        if (d.get("del") == true) b.delete(db.collection("chatDeleted").document(d.id))
                        b.delete(d.reference)
                    }
                    b.commit()
                }
                Tasks.whenAll(jobs).addOnSuccessListener {
                    val rest = listOf("live", "users", "adultPins", "exclusiveMarks")
                        .map { db.collection(it).document(u.uid).delete() }
                    Tasks.whenAllComplete(rest).addOnCompleteListener {
                        u.delete().addOnSuccessListener {
                            signOut()
                            reply(result, true)
                        }.addOnFailureListener { fail() }
                    }
                }.addOnFailureListener { fail() }
            }.addOnFailureListener { fail() }
    }

    /** As in the old app: the text is kept in chatDeleted and the message is marked deleted. */
    fun delete(rawId: String) {
        if (!ready()) return
        val u = auth.currentUser ?: return
        val id = docId(rawId) ?: return
        val ref = try { db.collection("chat").document(id) }
            catch (_: Exception) { error("Delete হয়নি"); return }
        try {
        ref.get().addOnSuccessListener { d ->
            // Safe casts as in start(): wrong-typed fields from
            // another client must not throw inside the listener.
            val owner = d.get("uid") as? String ?: return@addOnSuccessListener
            if (d.get("del") as? Boolean == true || (owner != u.uid && !isAdmin(u))) return@addOnSuccessListener
            val keep = hashMapOf<String, Any>("uid" to owner, "name" to ((d.get("name") as? String) ?: ""),
                "text" to ((d.get("text") as? String) ?: ""), "by" to u.uid, "byName" to name(u),
                "at" to FieldValue.serverTimestamp())
            (d.get("ts") as? com.google.firebase.Timestamp)?.let { keep["ts"] = it }
            val b = db.batch()
            b.set(db.collection("chatDeleted").document(id), keep)
            b.update(ref, mapOf("text" to "", "del" to true, "delBy" to u.uid))
            b.commit().addOnFailureListener { error("Delete হয়নি") }
        }.addOnFailureListener { error("Delete হয়নি") }
        } catch (_: Exception) { error("Delete হয়নি") }
    }

    /** Reads the same update record the old app publishes. */
    fun shows(result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "shows", "Firebase config নেই")
        try {
        db.collection("ownerShows").get()
            .addOnSuccessListener { snap ->
                reply(result, snap.documents.map { d ->
                    d.data.orEmpty().filterValues { it is String || it is Boolean || it is Number } + ("id" to d.id)
                })
            }
            .addOnFailureListener { replyError(result, "shows", it.message) }
        } catch (e: Exception) { replyError(result, "shows", e.message) }
    }

    fun showSave(data: Map<String, Any>, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "shows", "Firebase config নেই")
        val id = data["id"]?.toString()?.let { docId(it) }
        if (id == null || id == "null")
            return replyError(result, "shows", "bad id")
        // Firestore set() throws synchronously on unsupported value
        // types (nested lists/maps from a corrupt Dart payload);
        // shows() already only reads scalars back, so store scalars.
        // Cap strings too: a multi-MB field threw synchronously in
        // set() (Firestore 1 MiB doc limit) instead of replying.
        val clean = (data - "id").filterValues {
            it is String || it is Boolean || it is Number }
            .mapValues { if (it.value is String)
                (it.value as String).take(100_000) else it.value }
        if (clean.isEmpty()) return replyError(result, "shows", "bad data")
        try {
        db.collection("ownerShows").document(id)
            .set(clean, com.google.firebase.firestore.SetOptions.merge())
            .addOnSuccessListener { reply(result, null) }
            .addOnFailureListener { replyError(result, "shows", it.message) }
        } catch (e: Exception) { replyError(result, "shows", e.message) }
    }

    fun showDelete(rawId: String, result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "shows", "Firebase config নেই")
        val id = docId(rawId) ?: return replyError(result, "shows", "bad id")
        try {
        db.collection("ownerShows").document(id).delete()
            .addOnSuccessListener { reply(result, null) }
            .addOnFailureListener { replyError(result, "shows", it.message) }
        } catch (e: Exception) { replyError(result, "shows", e.message) }
    }

    private fun myVersionCode(): Long {
        @Suppress("DEPRECATION")
        return try {
            val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
            if (android.os.Build.VERSION.SDK_INT >= 28) info.longVersionCode
            else info.versionCode.toLong()
        } catch (e: Exception) { 0L }
    }

    /** pCloud direct-download link only: https, real pCloud host,
     *  no userinfo, and a direct shape (.apk path, pCloud API host,
     *  or download=1). A publink/show landing page is not a direct
     *  download and is rejected at publish time. */
    private fun pcloudDirect(raw: String): String? {
        if (raw.length > 600) return null
        val uri = try { android.net.Uri.parse(raw) } catch (e: Exception) { return null }
        if (uri.scheme != "https" || !uri.userInfo.isNullOrEmpty()) return null
        val host = uri.host?.lowercase() ?: return null
        val pcloud = host == "pcloud.com" || host.endsWith(".pcloud.com") ||
            host == "pcloud.link" || host.endsWith(".pcloud.link")
        if (!pcloud) return null
        val path = (uri.path ?: "").lowercase()
        val direct = path.endsWith(".apk") ||
            host.startsWith("api") && host.endsWith(".pcloud.com") ||
            uri.getQueryParameter("download") == "1"
        return if (direct) raw else null
    }

    fun latest(result: MethodChannel.Result) {
        if (!readyQuiet()) return replyError(result, "update", "Firebase config নেই")
        val mine = myVersionCode()
        try {
        db.collection("appUpdate").document("latest").get()
            .addOnSuccessListener { d ->
                val code = (d.get("code") as? Number)?.toLong() ?: (d.get("code") as? String)?.toLongOrNull() ?: 0L
                val min = (d.get("min") as? Number)?.toLong() ?: (d.get("min") as? String)?.toLongOrNull() ?: 0L
                // Only a pCloud direct link is ever offered. Never
                // force unless the offered APK satisfies the minimum.
                val url = (d.get("url") as? String)?.let { pcloudDirect(it.trim()) }
                reply(result, mapOf("newer" to (url != null && code > mine),
                    "force" to (url != null && mine > 0 && min > mine && code >= min),
                    "code" to code, "mine" to mine, "min" to min,
                    "name" to (d.get("name") as? String),
                    "url" to url,
                    "note" to (d.get("note") as? String)))
            }
            .addOnFailureListener { replyError(result, "update", it.message) }
        } catch (e: Exception) { replyError(result, "update", e.message) }
    }

    /** Publish the update record (Ruposh 2026-12-30). No loophole:
     *  signed-in, email-verified admin allowlist here in native AND
     *  Firestore rules re-check the same allowlist server-side, so a
     *  modified app or another account cannot write appUpdate.
     *  No secret exists in the app. Android itself refuses to
     *  install an update APK whose signature differs. */
    fun publishUpdate(json: String, result: MethodChannel.Result) {
        if (!readyQuiet()) return replyError(result, "update", "Firebase config নেই")
        val u = auth.currentUser
        if (u == null || !isAdmin(u))
            return replyError(result, "update", "admin only")
        try {
            val o = org.json.JSONObject(json)
            val code = o.optLong("code", 0L)
            val url = pcloudDirect(o.optString("url").trim())
                ?: return replyError(result, "update", "pcloud direct link only")
            if (code <= 0L || code > 999999999L)
                return replyError(result, "update", "bad version code")
            val min = o.optLong("min", 0L).coerceIn(0L, code)
            val data = hashMapOf<String, Any>(
                "code" to code,
                "name" to o.optString("name").trim().take(30),
                "url" to url,
                "note" to o.optString("note").trim().take(600),
                "min" to min,
                "by" to u.uid,
                "at" to FieldValue.serverTimestamp())
            db.collection("appUpdate").document("latest").set(data)
                .addOnSuccessListener { reply(result, true) }
                .addOnFailureListener { replyError(result, "update", it.message) }
        } catch (e: Exception) { replyError(result, "update", e.message) }
    }

    companion object { const val REQUEST = 4171 }
}
