package com.onair.tv

// Onair Music Part 6: Dart <-> MusicService bridge.
// Ruposh upload: place beside MainActivity.kt and call
//   MusicChannel.register(flutterEngine, this)
// inside configureFlutterEngine, next to the existing
// 'onair' channel registration. Nothing else changes.

import android.content.Context
import android.content.Intent
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

object MusicChannel {
    fun register(engine: FlutterEngine, context: Context) {
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "onair/music")
            .setMethodCallHandler { call, result ->
                fun send(action: String,
                         extras: Intent.() -> Unit = {}) {
                    val i = Intent(context, MusicService::class.java)
                        .setAction(action).apply(extras)
                    if (action == MusicService.ACTION_PLAY &&
                        Build.VERSION.SDK_INT >= 26) {
                        context.startForegroundService(i)
                    } else {
                        context.startService(i)
                    }
                }
                when (call.method) {
                    "play" -> {
                        val headers = call.argument<Map<String, String>>(
                            "headers") ?: emptyMap()
                        send(MusicService.ACTION_PLAY) {
                            putExtra("url",
                                call.argument<String>("url") ?: "")
                            putExtra("title",
                                call.argument<String>("title") ?: "")
                            putExtra("artist",
                                call.argument<String>("artist") ?: "")
                            putExtra("album",
                                call.argument<String>("album") ?: "")
                            putExtra("cover",
                                call.argument<String>("cover") ?: "")
                            putExtra("headers", HashMap(headers))
                        }
                        result.success(null)
                    }
                    "pause" -> { send(MusicService.ACTION_PAUSE)
                        result.success(null) }
                    "resume" -> { send(MusicService.ACTION_RESUME)
                        result.success(null) }
                    "seek" -> {
                        send(MusicService.ACTION_SEEK) {
                            putExtra("ms",
                                (call.argument<Number>("ms")
                                    ?.toLong() ?: 0L))
                        }
                        result.success(null)
                    }
                    "stop" -> { send(MusicService.ACTION_STOP)
                        result.success(null) }
                    else -> result.notImplemented()
                }
            }
        EventChannel(messenger, "onair/music/events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?,
                        sink: EventChannel.EventSink) {
                    MusicService.eventSink = { sink.success(it) }
                }
                override fun onCancel(args: Any?) {
                    MusicService.eventSink = null
                }
            })
    }
}
