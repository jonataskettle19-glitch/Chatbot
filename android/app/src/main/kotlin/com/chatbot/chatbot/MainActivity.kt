package com.chatbot.chatbot

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hifiPlayer: HiFiPcmPlayer? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val player = hifiPlayer ?: HiFiPcmPlayer().also { hifiPlayer = it }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.chatbot/hifi_audio")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "open" -> {
                            val sampleRate = call.argument<Int>("sampleRate") ?: 24000
                            val channelCount = call.argument<Int>("channelCount") ?: 1
                            player.open(sampleRate, channelCount)
                            result.success(true)
                        }
                        "write" -> {
                            val bytes = call.argument<ByteArray>("bytes") ?: ByteArray(0)
                            player.write(bytes)
                            result.success(true)
                        }
                        "flushImmediate" -> {
                            player.flushImmediate()
                            result.success(true)
                        }
                        "close" -> {
                            player.close()
                            result.success(true)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("hifi_audio_error", e.message, null)
                }
            }
    }

    override fun onDestroy() {
        hifiPlayer?.close()
        hifiPlayer = null
        super.onDestroy()
    }
}
