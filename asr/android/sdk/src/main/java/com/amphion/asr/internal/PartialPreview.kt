package com.amphion.asr.internal

import android.os.Handler
import android.os.HandlerThread
import com.k2fsa.sherpa.onnx.OnlineRecognizer

/**
 * 首字预览：VAD 判定开口后，在独立线程上用同一个 recognizer 另建临时 stream，
 * 把开口前后已到的 PCM 补静音收尾、以 greedy 不带热词解码一次，非空文本作为一条 partial 提前发布。
 *
 * 正式 stream 不受影响：临时 stream 用完即释放，预览文本只走 partial，不进 final、
 * 声纹、vadBegin 或时长计数。每句最多发布一次预览；正式 stream 出现非空 partial、
 * endpoint、final、stop 或 close 后，本句预览立即作废，迟到的结果按 token 丢弃。
 *
 * 线程：[observe]/[start]/[stop]/[isCurrent] 只在 decoder 线程调用；解码在 preview 线程；
 * [publish] 在 preview 线程回调，由调用方切回 decoder 线程后用 [isCurrent] 复核、发布并 [stop]。
 */
internal class PartialPreview(
    private val recognizer: OnlineRecognizer,
    private val sampleRate: Int,
    sessionId: Int,
    private val publish: (token: Long, text: String) -> Unit,
) {
    private val thread = HandlerThread("asr-preview-$sessionId").apply { start() }
    private val handler = Handler(thread.looper)

    private val lock = Any()
    private val history = FloatArray(sampleRate * HISTORY_MS / 1000)
    private var historyLen = 0
    private var historyPos = 0
    private var buffer: FloatArray? = null
    private var bufferLen = 0
    private var samplesSinceStart = 0
    private var token = 0L
    private var activeToken = NO_TOKEN
    private var attemptQueued = false

    init {
        handler.post { runCatching { recognizer.pinCurrentThread() } }
    }

    fun observe(samples: FloatArray) {
        if (samples.isEmpty()) return
        synchronized(lock) {
            for (s in samples) {
                history[historyPos] = s
                historyPos = (historyPos + 1) % history.size
            }
            historyLen = minOf(history.size, historyLen + samples.size)
            val buf = buffer ?: return
            val n = minOf(samples.size, buf.size - bufferLen)
            if (n > 0) {
                System.arraycopy(samples, 0, buf, bufferLen, n)
                bufferLen += n
            }
            samplesSinceStart += samples.size
            maybeQueueAttemptLocked()
        }
    }

    /** VAD 开口：取历史环中的预滚作为起点，等到开口后再积累 [FIRST_WAIT_MS] 再首次尝试。 */
    fun start() {
        synchronized(lock) {
            if (activeToken != NO_TOKEN) return
            token += 1
            activeToken = token
            val buf = FloatArray(sampleRate * MAX_AUDIO_MS / 1000)
            val start = (historyPos - historyLen + history.size) % history.size
            for (i in 0 until historyLen) buf[i] = history[(start + i) % history.size]
            buffer = buf
            bufferLen = historyLen
            samplesSinceStart = 0
            attemptQueued = false
            maybeQueueAttemptLocked()
        }
    }

    /** 本句预览结束（正式 partial/endpoint/final/stop）；迟到的预览结果随之失效。 */
    fun stop() {
        synchronized(lock) {
            if (activeToken == NO_TOKEN) return
            activeToken = NO_TOKEN
            token += 1
            buffer = null
            bufferLen = 0
        }
    }

    fun isCurrent(t: Long): Boolean = synchronized(lock) { activeToken == t && token == t }

    /** 关闭预览线程。之后不再有对 recognizer 的调用。 */
    fun close() {
        stop()
        handler.removeCallbacksAndMessages(null)
        thread.quitSafely()
    }

    fun awaitQuit(timeoutMs: Long): Boolean {
        return try {
            thread.join(timeoutMs)
            !thread.isAlive
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
    }

    private fun maybeQueueAttemptLocked() {
        if (activeToken == NO_TOKEN || attemptQueued) return
        if (samplesSinceStart < sampleRate * FIRST_WAIT_MS / 1000) return
        attemptQueued = true
        val t = activeToken
        handler.post { attempt(t) }
    }

    private fun attempt(t: Long) {
        val pcm = synchronized(lock) {
            if (activeToken != t) return
            buffer?.copyOf(bufferLen) ?: return
        }
        val text = NativeGuard.run("preview.decode") {
            val s = recognizer.createStream()
            try {
                // 预览只求早出字：native 对带此选项的单流用 greedy 解码、不挂热词（sherpa 补丁 0043）。
                s.setOption(PREVIEW_GREEDY_OPTION, "1")
                s.acceptWaveform(pcm, sampleRate)
                s.acceptWaveform(FloatArray(sampleRate * TAIL_MS / 1000), sampleRate)
                s.inputFinished()
                while (recognizer.isReady(s)) recognizer.decode(s)
                recognizer.getResult(s).text
            } finally {
                s.release()
            }
        }.let { if (it is NativeResult.Ok) it.value else "" }
        if (text.isNotBlank()) {
            // 不在这里 stop：decoder 线程复核 isCurrent 后发布，再由调用方 stop。本 token 不再重试。
            Logger.metric("kind=PREVIEW action=ready audioMs=${pcm.size * 1000L / sampleRate}")
            publish(t, text)
            return
        }
        synchronized(lock) {
            if (activeToken != t) return
            if (bufferLen >= (buffer?.size ?: 0)) {
                stopLockedNoToken()
                return
            }
            // 没出字：上一次算完后立即带上新到的音频再试。
            handler.post { attempt(t) }
        }
    }

    private fun stopLockedNoToken() {
        activeToken = NO_TOKEN
        token += 1
        buffer = null
        bufferLen = 0
    }

    companion object {
        private const val NO_TOKEN = -1L
        private const val PREVIEW_GREEDY_OPTION = "amphion.preview_greedy"
        /** 历史环长度：VAD 约在开口后 0.3 s 判定，环里需包含开口前约 0.2 s 的音频。 */
        const val HISTORY_MS = 600
        /** VAD 判定后再等这么久才首次尝试：模型通常要听到约 0.4~0.5 s 语音才吐字。 */
        const val FIRST_WAIT_MS = 150
        /** 收尾补静音时长，与正式收尾同量级，让模型把已听到的字吐出来。 */
        const val TAIL_MS = 800
        /** 单句预览最多使用的音频；超过仍无字即放弃，交给正式 partial。 */
        const val MAX_AUDIO_MS = 2500
    }
}
