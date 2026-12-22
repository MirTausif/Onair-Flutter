package com.onair.tv

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.api.signin.GoogleSignIn
import com.google.android.gms.auth.api.signin.GoogleSignInOptions
import com.google.android.gms.common.api.ApiException
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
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
    private val db get() = FirebaseFirestore.getInstance()
    private val auth get() = FirebaseAuth.getInstance()
    private val prefs get() = activity.getSharedPreferences("onair", Context.MODE_PRIVATE)

    fun init() {
        if (FirebaseApp.getApps(activity).isNotEmpty()) return
        FirebaseApp.initializeApp(activity, FirebaseOptions.Builder()
            .setApiKey("AIzaSyDPIjn0aNxbdYorCa28FyMpo5Z61SHSZlg")
            .setApplicationId("1:319621560540:android:bf6e5cc5b26a3200a41c19")
            .setProjectId("onair-by-tausif").build())
    }

    private fun google() = GoogleSignIn.getClient(activity,
        GoogleSignInOptions.Builder(GoogleSignInOptions.DEFAULT_SIGN_IN)
            .requestIdToken("319621560540-hhbebrp5h3r06oa6fpm0cpt2psr3n5lp.apps.googleusercontent.com")
            .requestEmail().build())

    private fun isAdmin(u: FirebaseUser) = u.isEmailVerified && u.email?.lowercase() in admins

    private fun name(u: FirebaseUser) =
        (prefs.getString("name_" + u.uid, null)?.takeIf { it.isNotBlank() }
            ?: u.displayName?.takeIf { it.isNotBlank() }
            ?: u.email?.substringBefore('@') ?: "User").take(40)

    private fun error(text: String) = channel.invokeMethod("chatError", text)

    private fun pushUser() {
        val u = auth.currentUser
        channel.invokeMethod("chatUser",
            u?.let { mapOf("uid" to it.uid, "name" to name(it), "admin" to isAdmin(it)) })
    }

    fun start() {
        pushUser()
        stop()
        reg = db.collection("chat").orderBy("ts", Query.Direction.DESCENDING).limit(150)
            .addSnapshotListener { snap, e ->
                if (e != null) { error("Chat আনা গেল না: ${e.code}"); return@addSnapshotListener }
                channel.invokeMethod("chatMessages", snap?.documents?.map { d ->
                    mapOf("id" to d.id, "uid" to d.getString("uid"), "name" to d.getString("name"),
                        "text" to d.getString("text"), "del" to (d.getBoolean("del") == true),
                        "ts" to (d.getTimestamp("ts")?.toDate()?.time ?: 0L))
                } ?: emptyList<Any>())
            }
    }

    fun stop() { reg?.remove(); reg = null }

    fun signIn() {
        val c = google()
        c.signOut().addOnCompleteListener { activity.startActivityForResult(c.signInIntent, REQUEST) }
    }

    fun onResult(data: Intent?) {
        try {
            val token = GoogleSignIn.getSignedInAccountFromIntent(data)
                .getResult(ApiException::class.java).idToken ?: return
            auth.signInWithCredential(GoogleAuthProvider.getCredential(token, null))
                .addOnSuccessListener { start() }
                .addOnFailureListener { error("Login হয়নি: ${it.message}") }
        } catch (e: ApiException) {
            if (e.statusCode != 12501) error("Login হয়নি (code ${e.statusCode})")
        }
    }

    fun signOut() { auth.signOut(); google().signOut(); pushUser() }

    fun rename(value: String) {
        val u = auth.currentUser ?: return
        prefs.edit().putString("name_" + u.uid, value.trim().take(40)).apply()
        pushUser()
    }

    fun send(text: String) {
        val u = auth.currentUser ?: return
        val t = text.trim().take(500)
        if (t.isEmpty()) return
        db.collection("chat").add(hashMapOf("uid" to u.uid, "name" to name(u), "text" to t,
            "adm" to isAdmin(u), "gold" to (u.isEmailVerified && u.email?.lowercase() == "tausif01729@gmail.com"),
            "ts" to FieldValue.serverTimestamp()))
            .addOnFailureListener { error("Message যায়নি। আপনি block বা timeout থাকতে পারেন।") }
    }

    /** As in the old app: the text is kept in chatDeleted and the message is marked deleted. */
    fun delete(id: String) {
        val u = auth.currentUser ?: return
        val ref = db.collection("chat").document(id)
        ref.get().addOnSuccessListener { d ->
            val owner = d.getString("uid") ?: return@addOnSuccessListener
            if (d.getBoolean("del") == true || (owner != u.uid && !isAdmin(u))) return@addOnSuccessListener
            val keep = hashMapOf<String, Any>("uid" to owner, "name" to (d.getString("name") ?: ""),
                "text" to (d.getString("text") ?: ""), "by" to u.uid, "byName" to name(u),
                "at" to FieldValue.serverTimestamp())
            d.getTimestamp("ts")?.let { keep["ts"] = it }
            val b = db.batch()
            b.set(db.collection("chatDeleted").document(id), keep)
            b.update(ref, mapOf("text" to "", "del" to true, "delBy" to u.uid))
            b.commit().addOnFailureListener { error("Delete হয়নি") }
        }.addOnFailureListener { error("Delete হয়নি") }
    }

    /** Reads the same update record the old app publishes. */
    fun shows(result: MethodChannel.Result) {
        init()
        db.collection("ownerShows").get()
            .addOnSuccessListener { snap ->
                result.success(snap.documents.map { d ->
                    d.data.orEmpty().filterValues { it is String || it is Boolean || it is Number } + ("id" to d.id)
                })
            }
            .addOnFailureListener { result.error("shows", it.message, null) }
    }

    fun showSave(data: Map<String, Any>, result: MethodChannel.Result) {
        init()
        db.collection("ownerShows").document(data["id"].toString())
            .set(data - "id", com.google.firebase.firestore.SetOptions.merge())
            .addOnSuccessListener { result.success(null) }
            .addOnFailureListener { result.error("shows", it.message, null) }
    }

    fun showDelete(id: String, result: MethodChannel.Result) {
        init()
        db.collection("ownerShows").document(id).delete()
            .addOnSuccessListener { result.success(null) }
            .addOnFailureListener { result.error("shows", it.message, null) }
    }

    fun latest(result: MethodChannel.Result) {
        init()
        val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
        @Suppress("DEPRECATION")
        val mine = if (android.os.Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
        db.collection("appUpdate").document("latest").get()
            .addOnSuccessListener { d ->
                val code = (d.get("code") as? Number)?.toLong() ?: (d.get("code") as? String)?.toLongOrNull() ?: 0L
                result.success(mapOf("newer" to (code > mine), "url" to d.getString("url"), "note" to d.getString("note")))
            }
            .addOnFailureListener { result.error("update", it.message, null) }
    }

    companion object { const val REQUEST = 4171 }
}
