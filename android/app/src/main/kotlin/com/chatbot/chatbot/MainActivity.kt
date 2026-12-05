package com.chatbot.chatbot

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hifiPlayer: HiFiPcmPlayer? = null
    private var speechChannel: MethodChannel? = null
    private var speechRecognizer: SpeechRecognizer? = null
    private val mainHandler = Handler(Looper.getMainLooper())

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

        val asrChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.chatbot/speech_asr")
        speechChannel = asrChannel
        asrChannel.setMethodCallHandler { call, result ->
            mainHandler.post {
                when (call.method) {
                    "startListening" -> {
                        val started = startNativeSpeech()
                        result.success(started)
                    }
                    "stopListening" -> {
                        stopNativeSpeech()
                        result.success(true)
                    }
                    "cancelListening" -> {
                        cancelNativeSpeech()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun startNativeSpeech(): Boolean {
        val hasMic = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic || !SpeechRecognizer.isRecognitionAvailable(this)) {
            return false
        }
        try {
            speechRecognizer?.destroy()
            val recognizer = SpeechRecognizer.createSpeechRecognizer(this)
            speechRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {
                    val norm = ((rmsdB + 2.0f) / 10.0f).coerceIn(0.08f, 1.0f).toDouble()
                    speechChannel?.invokeMethod("onRms", norm)
                }
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onError(error: Int) {
                    val msg = when (error) {
                        SpeechRecognizer.ERROR_AUDIO -> "Erro ao capturar áudio do microfone Android."
                        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Permita o acesso ao microfone nas configurações do Android."
                        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT ->
                            "Sem internet para o reconhecimento de fala nativo."
                        SpeechRecognizer.ERROR_NO_MATCH -> "Nenhuma fala reconhecida ainda — fale mais perto do microfone."
                        SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "Nenhuma voz detectada durante a escuta."
                        else -> "Falha no reconhecimento de fala nativo (código $error)."
                    }
                    speechChannel?.invokeMethod("onError", msg)
                }
                override fun onResults(results: Bundle?) {
                    val text = results
                        ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull()
                        ?.trim()
                        ?: ""
                    if (text.isNotEmpty()) {
                        speechChannel?.invokeMethod("onFinal", text)
                    }
                }
                override fun onPartialResults(partialResults: Bundle?) {
                    val text = partialResults
                        ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull()
                        ?.trim()
                        ?: ""
                    if (text.isNotEmpty()) {
                        speechChannel?.invokeMethod("onPartial", text)
                    }
                }
                override fun onEvent(eventType: Int, params: Bundle?) {}
            })

            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, "pt-BR")
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, "pt-BR")
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            }
            recognizer.startListening(intent)
            return true
        } catch (_: Exception) {
            return false
        }
    }

    private fun stopNativeSpeech() {
        try {
            speechRecognizer?.stopListening()
        } catch (_: Exception) {}
    }

    private fun cancelNativeSpeech() {
        try {
            speechRecognizer?.cancel()
            speechRecognizer?.destroy()
        } catch (_: Exception) {}
        speechRecognizer = null
    }

    override fun onDestroy() {
        cancelNativeSpeech()
        hifiPlayer?.close()
        hifiPlayer = null
        super.onDestroy()
    }
}
