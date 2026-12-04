package com.chatbot.chatbot

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Process
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Reprodutor PCM16 Hi-Fi em alta definição (USAGE_MEDIA + CONTENT_TYPE_SPEECH).
 *
 * Evita MODE_IN_COMMUNICATION/USAGE_VOICE_COMMUNICATION para eliminar o filtro abafado
 * e o chiado típico de ligação telefônica, mantendo corte instantâneo (<15 ms) na interrupção.
 */
class HiFiPcmPlayer {
    private data class PcmPacket(val generation: Long, val bytes: ByteArray)

    private val queue = LinkedBlockingQueue<PcmPacket>()
    private val generation = AtomicLong(0L)
    private val running = AtomicBoolean(false)
    private val trackLock = Any()

    private var audioTrack: AudioTrack? = null
    private var writerThread: Thread? = null
    private var currentSampleRate = 24000
    private var currentChannels = 1

    fun open(sampleRate: Int, channelCount: Int) {
        if (running.get() && currentSampleRate == sampleRate && currentChannels == channelCount && audioTrack != null) {
            return
        }
        close()

        val channelMask = if (channelCount == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
        val minBytes = AudioTrack.getMinBufferSize(sampleRate, channelMask, AudioFormat.ENCODING_PCM_16BIT)
        if (minBytes <= 0) {
            throw IllegalStateException("AudioTrack.getMinBufferSize falhou: $minBytes")
        }
        val ringBytes = maxOf(minBytes * 4, (sampleRate * 2 * channelCount * 360) / 1000)

        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(sampleRate)
            .setChannelMask(channelMask)
            .build()

        val track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(format)
            .setBufferSizeInBytes(ringBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()

        if (track.state != AudioTrack.STATE_INITIALIZED) {
            track.release()
            throw IllegalStateException("AudioTrack falhou ao inicializar em ${sampleRate}Hz")
        }

        synchronized(trackLock) {
            audioTrack = track
            currentSampleRate = sampleRate
            currentChannels = channelCount
        }
        running.set(true)

        val thread = Thread({ writerLoop() }, "ChatbotHiFiAudio").apply {
            isDaemon = true
            start()
        }
        writerThread = thread
    }

    fun write(bytes: ByteArray) {
        if (!running.get() || bytes.isEmpty()) return
        queue.offer(PcmPacket(generation.get(), bytes))
    }

    fun flushImmediate() {
        generation.incrementAndGet()
        queue.clear()
        synchronized(trackLock) {
            val t = audioTrack ?: return
            if (t.state == AudioTrack.STATE_INITIALIZED) {
                try {
                    if (t.playState == AudioTrack.PLAYSTATE_PLAYING) {
                        t.pause()
                    }
                    t.flush()
                } catch (_: IllegalStateException) {
                }
            }
        }
    }

    fun close() {
        running.set(false)
        generation.incrementAndGet()
        queue.clear()
        val t = writerThread
        writerThread = null
        t?.interrupt()
        try {
            t?.join(250)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        synchronized(trackLock) {
            val track = audioTrack
            audioTrack = null
            if (track != null) {
                try {
                    if (track.playState == AudioTrack.PLAYSTATE_PLAYING) {
                        track.pause()
                    }
                    track.flush()
                } catch (_: IllegalStateException) {
                }
                track.release()
            }
        }
    }

    private fun writerLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        val sliceBytes = 960

        while (running.get()) {
            val packet = try {
                queue.poll(100, TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                continue
            } ?: continue

            var offset = 0
            while (running.get() && offset < packet.bytes.size && packet.generation == generation.get()) {
                val len = minOf(sliceBytes, packet.bytes.size - offset)
                var wrote = 0
                synchronized(trackLock) {
                    if (!running.get() || packet.generation != generation.get()) {
                        return@synchronized
                    }
                    val track = audioTrack ?: return@synchronized
                    if (track.state != AudioTrack.STATE_INITIALIZED) {
                        return@synchronized
                    }
                    if (track.playState != AudioTrack.PLAYSTATE_PLAYING) {
                        track.play()
                    }
                    wrote = track.write(packet.bytes, offset, len, AudioTrack.WRITE_NON_BLOCKING)
                }
                if (wrote > 0) {
                    offset += wrote
                } else if (wrote == 0) {
                    try {
                        Thread.sleep(3)
                    } catch (_: InterruptedException) {
                        break
                    }
                } else {
                    break
                }
            }
        }
    }
}
