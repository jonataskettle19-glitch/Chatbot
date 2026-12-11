package com.chatbot.chatbot

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.Display
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hifiPlayer: HiFiPcmPlayer? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableHighRefreshRate()
    }

    override fun onResume() {
        super.onResume()
        enableHighRefreshRate()
    }

    /**
     * Desbloqueia 120 Hz nativos (ex: Samsung Galaxy A36 Super AMOLED 120 Hz)
     * selecionando o DisplayMode de maior taxa de atualização na mesma resolução física.
     */
    private fun enableHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            val activeDisplay: Display? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay
            }
            val currentMode = activeDisplay?.mode ?: return
            val supportedModes = activeDisplay.supportedModes ?: return
            val bestMode = supportedModes
                .filter {
                    it.physicalWidth == currentMode.physicalWidth &&
                        it.physicalHeight == currentMode.physicalHeight
                }
                .maxByOrNull { it.refreshRate }
                ?: supportedModes.maxByOrNull { it.refreshRate }
                ?: return

            val attrs = window.attributes
            if (attrs.preferredDisplayModeId != bestMode.modeId ||
                attrs.preferredRefreshRate != bestMode.refreshRate
            ) {
                attrs.preferredDisplayModeId = bestMode.modeId
                attrs.preferredRefreshRate = bestMode.refreshRate
                window.attributes = attrs
            }
        } catch (_: Throwable) {
            // Dispositivo/emulador sem múltiplos modos de taxa de atualização.
        }
    }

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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.chatbot/browser")
            .setMethodCallHandler { call, result ->
                if (call.method == "openUrl") {
                    val rawUrl = (call.argument<String>("url") ?: "").trim()
                    if (rawUrl.startsWith("https://") || rawUrl.startsWith("http://")) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(rawUrl)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        hifiPlayer?.close()
        hifiPlayer = null
        super.onDestroy()
    }
}
