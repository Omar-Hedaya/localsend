package org.localsend.localsend_app

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Lightweight 16 kHz mono 16-bit PCM microphone streamer for live TinyASR FFI dictation.
 */
class PcmMicStreamer(
    private val onPcmChunk: (ByteArray) -> Unit,
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val running = AtomicBoolean(false)

    @Volatile
    private var recorder: AudioRecord? = null

    @Volatile
    private var worker: Thread? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(CHUNK_BYTES)
        val bufferSize = maxOf(minBuf * 2, CHUNK_BYTES * 2)

        val rec = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferSize,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "Failed creating AudioRecord for live PCM stream", t)
            return false
        }

        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            Log.w(TAG, "AudioRecord failed to initialize (state=${rec.state})")
            runCatching { rec.release() }
            return false
        }

        try {
            rec.startRecording()
        } catch (t: Throwable) {
            Log.w(TAG, "Failed starting AudioRecord", t)
            runCatching { rec.release() }
            return false
        }

        recorder = rec
        running.set(true)
        worker = Thread({
            val buf = ByteArray(CHUNK_BYTES)
            while (running.get()) {
                val read = try {
                    rec.read(buf, 0, buf.size)
                } catch (_: Throwable) {
                    break
                }
                if (read > 0) {
                    val copy = buf.copyOf(read)
                    mainHandler.post {
                        if (running.get()) onPcmChunk(copy)
                    }
                } else if (read == 0) {
                    runCatching { Thread.sleep(5L) }
                } else {
                    Log.w(TAG, "AudioRecord.read returned $read")
                    runCatching { Thread.sleep(10L) }
                }
            }
        }, "VeSec-PcmMicStreamer").apply { start() }
        return true
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) {
            releaseRecorder()
            return
        }
        val t = worker
        worker = null
        try {
            t?.join(400L)
        } catch (_: InterruptedException) {
        }
        releaseRecorder()
    }

    private fun releaseRecorder() {
        val rec = recorder
        recorder = null
        if (rec != null) {
            runCatching { rec.stop() }
            runCatching { rec.release() }
        }
    }

    companion object {
        private const val TAG = "PcmMicStreamer"
        private const val SAMPLE_RATE = 16_000
        private const val CHUNK_BYTES = 5_120 // 2560 samples = 160 ms @ 16 kHz mono 16-bit
    }
}
