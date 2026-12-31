/* Onair TinyASR JNI shim.
 *
 * Bridges com.onair.tv.TinyAsrNative (Kotlin) to the TinyASR C API
 * (github.com/dkaraush/tinyasr, Apache License 2.0; voice activity
 * detection by Silero VAD, MIT). Built in CI: this file + libtinyasr.a
 * (Rust static lib, pinned commit) -> libtinyasr_jni.so (arm64-v8a).
 *
 * Threading: every call for one model/session must come from the same
 * Kotlin worker thread. nativeLoad pins that thread to the big CPU
 * cores before loading, so the recognizer's helper threads inherit the
 * affinity (upstream header guidance; mixing big+little cores is
 * slower because each step waits for its slowest thread).
 */
#define _GNU_SOURCE
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <sched.h>
#include <unistd.h>

#include "tinyasr.h"

/* Pin the calling thread to big cores; returns how many recognizer
 * threads to use (1..4). Falls back to no pinning when cpu_capacity
 * is unavailable. */
static int pin_big_cores(void) {
    long online = sysconf(_SC_NPROCESSORS_ONLN);
    if (online < 1) online = 1;
    if (online > 64) online = 64;

    long cap[64];
    long max_cap = 0;
    int have_cap = 0;
    for (long i = 0; i < online; i++) {
        char path[96];
        snprintf(path, sizeof(path),
                 "/sys/devices/system/cpu/cpu%ld/cpu_capacity", i);
        FILE *f = fopen(path, "r");
        cap[i] = 0;
        if (f) {
            long v = 0;
            if (fscanf(f, "%ld", &v) == 1 && v > 0) {
                cap[i] = v;
                have_cap = 1;
                if (v > max_cap) max_cap = v;
            }
            fclose(f);
        }
    }
    if (!have_cap || max_cap <= 0) {
        return online >= 4 ? 4 : (int)online;
    }

    /* Cores at >=90% of max capacity; if that is a single prime core,
     * widen to >=60% so two threads can still help. Never little
     * cores, never more than 4 threads. */
    for (int pct = 90; pct >= 60; pct -= 30) {
        cpu_set_t set;
        CPU_ZERO(&set);
        int count = 0;
        for (long i = 0; i < online && count < 4; i++) {
            if (cap[i] * 100 >= max_cap * pct) {
                CPU_SET((int)i, &set);
                count++;
            }
        }
        if (count >= 2 || pct == 60) {
            if (count >= 1) {
                sched_setaffinity(0, sizeof(set), &set);
            }
            return count >= 1 ? count : 1;
        }
    }
    return 1;
}

/* TinyASR returns standard UTF-8; NewStringUTF expects modified
 * UTF-8 and mangles non-BMP characters, so decode to UTF-16. */
static jstring to_jstring(JNIEnv *env, const char *s) {
    if (!s) return NULL;
    size_t cap = strlen(s) + 1;
    jchar *buf = (jchar *)malloc(cap * sizeof(jchar));
    if (!buf) return (*env)->NewStringUTF(env, s);
    size_t out = 0;
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        uint32_t cp;
        if (*p < 0x80) {
            cp = *p++;
        } else if ((*p & 0xE0) == 0xC0 && (p[1] & 0xC0) == 0x80) {
            cp = ((uint32_t)(*p & 0x1F) << 6) | (p[1] & 0x3F);
            p += 2;
        } else if ((*p & 0xF0) == 0xE0 && (p[1] & 0xC0) == 0x80 &&
                   (p[2] & 0xC0) == 0x80) {
            cp = ((uint32_t)(*p & 0x0F) << 12) |
                 ((uint32_t)(p[1] & 0x3F) << 6) | (p[2] & 0x3F);
            p += 3;
        } else if ((*p & 0xF8) == 0xF0 && (p[1] & 0xC0) == 0x80 &&
                   (p[2] & 0xC0) == 0x80 && (p[3] & 0xC0) == 0x80) {
            cp = ((uint32_t)(*p & 0x07) << 18) |
                 ((uint32_t)(p[1] & 0x3F) << 12) |
                 ((uint32_t)(p[2] & 0x3F) << 6) | (p[3] & 0x3F);
            p += 4;
        } else {
            cp = 0xFFFD;
            p++;
        }
        if (cp < 0x10000) {
            buf[out++] = (jchar)cp;
        } else {
            cp -= 0x10000;
            buf[out++] = (jchar)(0xD800 + (cp >> 10));
            buf[out++] = (jchar)(0xDC00 + (cp & 0x3FF));
        }
    }
    jstring result = (*env)->NewString(env, buf, (jsize)out);
    free(buf);
    return result;
}

JNIEXPORT jint JNICALL
Java_com_onair_tv_TinyAsrNative_nativeVersion(JNIEnv *env, jobject thiz) {
    (void)env; (void)thiz;
    return (jint)tinyasr_version();
}

/* Load a language pack (.tzf, uncompressed) + Silero VAD (.onnx).
 * Returns the model handle, or 0 with the reason in errOut[0]. */
JNIEXPORT jlong JNICALL
Java_com_onair_tv_TinyAsrNative_nativeLoad(JNIEnv *env, jobject thiz,
                                           jstring asr_path, jstring vad_path,
                                           jobjectArray err_out) {
    (void)thiz;
    const char *asr = (*env)->GetStringUTFChars(env, asr_path, NULL);
    const char *vad = (*env)->GetStringUTFChars(env, vad_path, NULL);
    if (!asr || !vad) {
        if (asr) (*env)->ReleaseStringUTFChars(env, asr_path, asr);
        if (vad) (*env)->ReleaseStringUTFChars(env, vad_path, vad);
        return 0;
    }
    char err[512];
    err[0] = '\0';
    int threads = pin_big_cores();
    tinyasr_models *m = tinyasr_load_file(asr, vad, err, sizeof(err));
    if (m) {
        tinyasr_set_threads(m, (uint32_t)threads);
    } else if (err_out && (*env)->GetArrayLength(env, err_out) > 0) {
        (*env)->SetObjectArrayElement(
            env, err_out, 0,
            to_jstring(env, err[0] ? err : "model load failed"));
    }
    (*env)->ReleaseStringUTFChars(env, asr_path, asr);
    (*env)->ReleaseStringUTFChars(env, vad_path, vad);
    return (jlong)(intptr_t)m;
}

JNIEXPORT void JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFree(JNIEnv *env, jobject thiz,
                                           jlong models) {
    (void)env; (void)thiz;
    tinyasr_free((tinyasr_models *)(intptr_t)models);
}

/* Live dictation session for exactly one language code. context may be
 * NULL/empty; it biases recognition toward expected words (names,
 * codes). beam 0 = library default. */
JNIEXPORT jlong JNICALL
Java_com_onair_tv_TinyAsrNative_nativeSessionNew(JNIEnv *env, jobject thiz,
                                                 jlong models, jstring lang,
                                                 jstring context,
                                                 jobjectArray err_out) {
    (void)thiz;
    const char *l = (*env)->GetStringUTFChars(env, lang, NULL);
    if (!l) return 0;
    char err[512];
    err[0] = '\0';
    tinyasr_session *s = tinyasr_session_new(
        (const tinyasr_models *)(intptr_t)models, l, NULL, 0, 0,
        err, sizeof(err));
    if (s && context) {
        const char *c = (*env)->GetStringUTFChars(env, context, NULL);
        if (c && c[0]) {
            tinyasr_session_set_context(s, c, NULL, NULL, 0.0f);
        }
        if (c) (*env)->ReleaseStringUTFChars(env, context, c);
    } else if (!s && err_out && (*env)->GetArrayLength(env, err_out) > 0) {
        (*env)->SetObjectArrayElement(
            env, err_out, 0,
            to_jstring(env, err[0] ? err : "session failed"));
    }
    (*env)->ReleaseStringUTFChars(env, lang, l);
    return (jlong)(intptr_t)s;
}

/* Push 16 kHz mono float PCM in [-1,1]; returns the JSON event array
 * (commit / partial / eou), copied before the next native call. */
JNIEXPORT jstring JNICALL
Java_com_onair_tv_TinyAsrNative_nativeSessionPush(JNIEnv *env, jobject thiz,
                                                  jlong session,
                                                  jfloatArray pcm) {
    (void)thiz;
    jsize n = (*env)->GetArrayLength(env, pcm);
    jfloat *buf = (*env)->GetFloatArrayElements(env, pcm, NULL);
    if (!buf) return NULL;
    const char *json = tinyasr_session_push(
        (tinyasr_session *)(intptr_t)session, buf, (size_t)n);
    jstring out = to_jstring(env, json);
    (*env)->ReleaseFloatArrayElements(env, pcm, buf, JNI_ABORT);
    return out;
}

JNIEXPORT jstring JNICALL
Java_com_onair_tv_TinyAsrNative_nativeSessionFinish(JNIEnv *env, jobject thiz,
                                                    jlong session) {
    (void)thiz;
    return to_jstring(env, tinyasr_session_finish(
                               (tinyasr_session *)(intptr_t)session));
}

JNIEXPORT void JNICALL
Java_com_onair_tv_TinyAsrNative_nativeSessionFree(JNIEnv *env, jobject thiz,
                                                  jlong session) {
    (void)env; (void)thiz;
    tinyasr_session_free((tinyasr_session *)(intptr_t)session);
}

/* Recorded-audio transcription (voice notes): file_new, push PCM in
 * chunks draining nativeFileNext after each, finish, drain to NULL. */
JNIEXPORT jlong JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFileNew(JNIEnv *env, jobject thiz,
                                              jlong models, jstring lang,
                                              jstring context,
                                              jobjectArray err_out) {
    (void)thiz;
    const char *l = (*env)->GetStringUTFChars(env, lang, NULL);
    if (!l) return 0;
    char err[512];
    err[0] = '\0';
    tinyasr_file *f = tinyasr_file_new(
        (const tinyasr_models *)(intptr_t)models, l, 0, err, sizeof(err));
    if (f && context) {
        const char *c = (*env)->GetStringUTFChars(env, context, NULL);
        if (c && c[0]) {
            tinyasr_file_set_context(f, c, NULL, NULL, 0.0f);
        }
        if (c) (*env)->ReleaseStringUTFChars(env, context, c);
    } else if (!f && err_out && (*env)->GetArrayLength(env, err_out) > 0) {
        (*env)->SetObjectArrayElement(
            env, err_out, 0,
            to_jstring(env, err[0] ? err : "file session failed"));
    }
    (*env)->ReleaseStringUTFChars(env, lang, l);
    return (jlong)(intptr_t)f;
}

JNIEXPORT void JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFilePush(JNIEnv *env, jobject thiz,
                                               jlong file, jfloatArray pcm) {
    (void)thiz;
    jsize n = (*env)->GetArrayLength(env, pcm);
    jfloat *buf = (*env)->GetFloatArrayElements(env, pcm, NULL);
    if (!buf) return;
    tinyasr_file_push((tinyasr_file *)(intptr_t)file, buf, (size_t)n);
    (*env)->ReleaseFloatArrayElements(env, pcm, buf, JNI_ABORT);
}

/* Next drained JSON word array, or NULL when more audio is needed /
 * transcription is complete. */
JNIEXPORT jstring JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFileNext(JNIEnv *env, jobject thiz,
                                               jlong file) {
    (void)thiz;
    return to_jstring(env,
                      tinyasr_file_next((tinyasr_file *)(intptr_t)file));
}

JNIEXPORT void JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFileFinish(JNIEnv *env, jobject thiz,
                                                 jlong file) {
    (void)thiz;
    tinyasr_file_finish((tinyasr_file *)(intptr_t)file);
}

JNIEXPORT void JNICALL
Java_com_onair_tv_TinyAsrNative_nativeFileFree(JNIEnv *env, jobject thiz,
                                               jlong file) {
    (void)env; (void)thiz;
    tinyasr_file_free((tinyasr_file *)(intptr_t)file);
}
