package com.chatbot.chatbot

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.view.Display
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hifiPlayer: HiFiPcmPlayer? = null

    // Ponte nativa 0 ms para ditado contínuo no Android (SpeechRecognizer em tempo real)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var speechRecognizer: SpeechRecognizer? = null
    private var speechEventSink: EventChannel.EventSink? = null
    private var isSpeechActive = false
    private var speechLanguage = "pt-BR"
    private val committedSegments = StringBuilder()
    private var latestPartial = ""
    private var restartRunnable: Runnable? = null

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

    private fun currentFullTranscript(): String {
        val base = committedSegments.toString().trim()
        val part = latestPartial.trim()
        return when {
            base.isEmpty() -> part
            part.isEmpty() -> base
            else -> "$base $part"
        }
    }

    private fun emitSpeechEvent(payload: Map<String, Any?>) {
        mainHandler.post {
            speechEventSink?.success(payload)
        }
    }

    private fun buildRecognizerIntent(): Intent =
        Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, speechLanguage)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, speechLanguage)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 15000L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 15000L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 1500L)
        }

    private fun scheduleSpeechRestart(delayMs: Long) {
        restartRunnable?.let { mainHandler.removeCallbacks(it) }
        val r = Runnable {
            if (!isSpeechActive) return@Runnable
            try {
                speechRecognizer?.startListening(buildRecognizerIntent())
            } catch (_: Throwable) {
                recreateAndListen()
            }
        }
        restartRunnable = r
        mainHandler.postDelayed(r, delayMs)
    }

    private fun recreateAndListen() {
        if (!isSpeechActive) return
        try {
            speechRecognizer?.destroy()
        } catch (_: Throwable) {}
        speechRecognizer = SpeechRecognizer.createSpeechRecognizer(this).apply {
            setRecognitionListener(createRecognitionListener())
            startListening(buildRecognizerIntent())
        }
    }

    private fun createRecognitionListener(): RecognitionListener = object : RecognitionListener {
        override fun onReadyForSpeech(params: Bundle?) {}
        override fun onBeginningOfSpeech() {}

        override fun onRmsChanged(rmsdB: Float) {
            if (!isSpeechActive) return
            val norm = ((rmsdB + 2.0f) / 12.0f).coerceIn(0.08f, 1.0f)
            emitSpeechEvent(mapOf("type" to "rms", "level" to norm.toDouble()))
        }

        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEndOfSpeech() {}

        override fun onError(error: Int) {
            if (!isSpeechActive) return
            val isSoftTimeout = error == SpeechRecognizer.ERROR_NO_MATCH ||
                error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT ||
                error == SpeechRecognizer.ERROR_CLIENT ||
                error == SpeechRecognizer.ERROR_RECOGNIZER_BUSY
            if (isSoftTimeout) {
                if (latestPartial.isNotBlank()) {
                    if (committedSegments.isNotEmpty()) committedSegments.append(' ')
                    committedSegments.append(latestPartial.trim())
                    latestPartial = ""
                    emitSpeechEvent(mapOf("type" to "partial", "text" to currentFullTranscript()))
                }
                scheduleSpeechRestart(140L)
            } else {
                isSpeechActive = false
                emitSpeechEvent(mapOf("type" to "error", "code" to error, "fatal" to true))
            }
        }

        override fun onResults(results: Bundle?) {
            val matches = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
            val best = matches?.firstOrNull()?.trim().orEmpty()
            if (best.isNotEmpty()) {
                if (committedSegments.isNotEmpty()) committedSegments.append(' ')
                committedSegments.append(best)
            } else if (latestPartial.isNotBlank()) {
                if (committedSegments.isNotEmpty()) committedSegments.append(' ')
                committedSegments.append(latestPartial.trim())
            }
            latestPartial = ""
            emitSpeechEvent(mapOf("type" to "partial", "text" to currentFullTranscript()))
            if (isSpeechActive) {
                scheduleSpeechRestart(60L)
            }
        }

        override fun onPartialResults(partialResults: Bundle?) {
            if (!isSpeechActive) return
            val matches = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
            val part = matches?.firstOrNull()?.trim().orEmpty()
            if (part.isNotEmpty()) {
                latestPartial = part
                emitSpeechEvent(mapOf("type" to "partial", "text" to currentFullTranscript()))
            }
        }

        override fun onEvent(eventType: Int, params: Bundle?) {}
    }

    private fun startNativeSpeech(lang: String): Boolean {
        if (!SpeechRecognizer.isRecognitionAvailable(this)) return false
        restartRunnable?.let { mainHandler.removeCallbacks(it) }
        committedSegments.clear()
        latestPartial = ""
        speechLanguage = if (lang.isBlank()) "pt-BR" else lang
        isSpeechActive = true
        try {
            speechRecognizer?.destroy()
            speechRecognizer = SpeechRecognizer.createSpeechRecognizer(this).apply {
                setRecognitionListener(createRecognitionListener())
                startListening(buildRecognizerIntent())
            }
            return true
        } catch (_: Throwable) {
            isSpeechActive = false
            return false
        }
    }

    private fun stopNativeSpeech(discard: Boolean): String {
        isSpeechActive = false
        restartRunnable?.let { mainHandler.removeCallbacks(it) }
        restartRunnable = null
        val finalTranscript = if (discard) "" else currentFullTranscript()
        try {
            speechRecognizer?.stopListening()
            speechRecognizer?.cancel()
            speechRecognizer?.destroy()
        } catch (_: Throwable) {}
        speechRecognizer = null
        committedSegments.clear()
        latestPartial = ""
        return finalTranscript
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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.chatbot/speech")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(SpeechRecognizer.isRecognitionAvailable(this))
                    "start" -> {
                        val lang = call.argument<String>("language") ?: "pt-BR"
                        result.success(startNativeSpeech(lang))
                    }
                    "stop" -> result.success(stopNativeSpeech(discard = false))
                    "cancel" -> {
                        stopNativeSpeech(discard = true)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.chatbot/speech_events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    speechEventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    speechEventSink = null
                }
            })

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
        stopNativeSpeech(discard = true)
        hifiPlayer?.close()
        hifiPlayer = null
        super.onDestroy()
    }
}
