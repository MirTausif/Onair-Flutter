package com.onair.tv

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.api.signin.GoogleSignIn
import com.google.android.gms.auth.api.signin.GoogleSignInOptions
import com.google.android.gms.common.api.ApiException
import com.google.firebase.FirebaseApp
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseUser
import com.google.firebase.auth.GoogleAuthProvider
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.ListenerRegistration
import com.google.firebase.firestore.Query
import io.flutter.plugin.common.MethodChannel

/** Login and community chat. Same Firebase project and document format as the old app. */
class Chat(private val activity: Activity, private val channel: MethodChannel) {
    private val admins = setOf("its.ruposhh@gmail.com", "tausif01729@gmail.com")
    private var reg: ListenerRegistration? = null
    private var warned = false // config-missing error shown once, not per call
    private val db get() = FirebaseFirestore.getInstance()
    private val auth get() = FirebaseAuth.getInstance()
    private val prefs get() = activity.getSharedPreferences("onair", Context.MODE_PRIVATE)

    /** True only when the google-services plugin generated its resources. */
    private fun hasConfig(): Boolean =
        activity.resources.getIdentifier(
            "google_app_id", "string", activity.packageName) != 0

    fun init() {
        // No keys in code or repo: config comes only from a
        // google-services.json that Ruposh supplies at build time
        // (GitHub secret -> android/app/google-services.json) plus
        // the com.google.gms.google-services Gradle plugin, which
        // generates the google_app_id / default_web_client_id
        // resources checked here. The workflow currently adds the
        // Firebase libraries but neither the json nor the plugin, so
        // chat stays honestly off; applying the plugin without the
        // json would fail the build, and committing the json would
        // put Firebase identifiers in the repo. Removing the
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

    private fun isAdmin(u: FirebaseUser) = u.isEmailVerified && u.email?.lowercase() in admins

    /** For the Flutter admin gate: verified admin only, else false. */
    fun adminVerified(): Boolean {
        init()
        val u = auth.currentUser ?: return false
        return isAdmin(u)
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
            u?.let { mapOf("uid" to it.uid, "name" to name(it), "admin" to isAdmin(it)) })
    }

    private fun ready(): Boolean {
        init()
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
        } catch (e: Exception) { error("Chat আনা গেল না") }
    }

    fun stop() { try { reg?.remove() } catch (_: Exception) { }; reg = null }

    fun signIn() {
        if (!ready()) return
        // Without default_web_client_id (google-services plugin) the
        // sign-in returns no ID token and login silently does
        // nothing; say so instead of opening a dead picker.
        if (activity.resources.getIdentifier(
                "default_web_client_id", "string", activity.packageName) == 0) {
            error("Login এখন চালু নেই (Firebase config নেই)")
            return
        }
        val c = google()
        c.signOut().addOnCompleteListener {
            // Sign-out can complete after the activity finished:
            // launching the picker then is a dead/crashing start.
            if (activity.isFinishing || activity.isDestroyed) return@addOnCompleteListener
            try {
                activity.startActivityForResult(c.signInIntent, REQUEST)
            } catch (e: Exception) {
                error("Login এখন চালু নেই (Google sign-in পাওয়া যায়নি)")
            }
        }
    }

    fun onResult(data: Intent?) {
        if (!ready()) return
        try {
            val token = GoogleSignIn.getSignedInAccountFromIntent(data)
                .getResult(ApiException::class.java).idToken
            if (token.isNullOrEmpty()) {
                error("Login হয়নি (Firebase config নেই)")
                return
            }
            auth.signInWithCredential(GoogleAuthProvider.getCredential(token, null))
                .addOnSuccessListener { start() }
                .addOnFailureListener { error("Login হয়নি: ${it.message}") }
        } catch (e: ApiException) {
            if (e.statusCode != 12501) error("Login হয়নি (code ${e.statusCode})")
        } catch (e: Exception) {
            // Null/corrupt result intent throws non-Api exceptions.
            error("Login হয়নি")
        }
    }

    fun signOut() {
        if (!ready()) return
        try { auth.signOut() } catch (_: Exception) { }
        try { google().signOut() } catch (_: Exception) { }
        pushUser()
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
            "adm" to isAdmin(u), "gold" to (u.isEmailVerified && u.email?.lowercase() == "tausif01729@gmail.com"),
            "ts" to FieldValue.serverTimestamp()))
            .addOnFailureListener { error("Message যায়নি। আপনি block বা timeout থাকতে পারেন।") }
        } catch (_: Exception) { error("Message যায়নি।") }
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

    fun latest(result: MethodChannel.Result) {
        if (!ready()) return replyError(result, "update", "Firebase config নেই")
        @Suppress("DEPRECATION")
        val mine = try {
            val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
            if (android.os.Build.VERSION.SDK_INT >= 28) info.longVersionCode
            else info.versionCode.toLong()
        } catch (e: Exception) { 0L }
        try {
        db.collection("appUpdate").document("latest").get()
            .addOnSuccessListener { d ->
                val code = (d.get("code") as? Number)?.toLong() ?: (d.get("code") as? String)?.toLongOrNull() ?: 0L
                reply(result, mapOf("newer" to (code > mine),
                    "url" to (d.get("url") as? String),
                    "note" to (d.get("note") as? String)))
            }
            .addOnFailureListener { replyError(result, "update", it.message) }
        } catch (e: Exception) { replyError(result, "update", e.message) }
    }

    companion object { const val REQUEST = 4171 }
}
