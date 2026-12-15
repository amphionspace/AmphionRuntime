package com.amphion.asr.internal

import android.os.Handler
import android.os.HandlerThread
import com.k2fsa.sherpa.onnx.OnlineRecognizer
import kotlin.math.sqrt

/**
 * 首字占位预览：只为会话第一句，在开口后尽早给出一个字，随后由正式结果替换。
 *
 * 预览字不是识别结果：预览流以很重的空白惩罚 greedy 解码（sherpa 补丁 0043/0044），从极少的音频
 * 也会吐字，内容大多与实际所说无关，只取第一个字（英文取第一个词）。正式 stream 不受影响：
 * 预览流用完即释放，预览文本只走 partial，不进 final、声纹、vadBegin 或时长计数。
 *
 * 时序：能量检测（自适应底噪）先于 VAD 判定开口约 0.2 s 触发，立即解码；结果先扣住，
 * 等 VAD 判定开口（[start]）后才发布。VAD 未判定开口的触发视为噪声，超时作废。
 * 本会话一旦出过非空文字（预览或正式 partial/final），[finishForSession] 后不再启动。
 *
 * 线程：[observe]/[start]/[stop]/[finishForSession]/[isCurrent] 只在 decoder 线程调用；解码在 preview
 * 线程；[publish] 由调用方切回 decoder 线程后用 [isCurrent] 复核、发布。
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
    private var samplesSinceTrigger = 0
    private var token = 0L
    private var activeToken = NO_TOKEN
    private var confirmed = false
    private var attemptQueued = false
    private var heldText: String? = null
    private var sessionDone = false

    // 能量触发：20 ms 窗 RMS，底噪快降慢升。
    private val windowSamples = sampleRate * ENERGY_WINDOW_MS / 1000
    private var windowSquareSum = 0.0
    private var windowFill = 0
    private var noiseFloor = -1.0
    private var loudWindows = 0

    init {
        handler.post { runCatching { recognizer.pinCurrentThread() } }
    }

    fun observe(samples: FloatArray) {
        if (samples.isEmpty()) return
        synchronized(lock) {
            if (sessionDone) return
            for (s in samples) {
                history[historyPos] = s
                historyPos = (historyPos + 1) % history.size
                windowSquareSum += s * s
                windowFill += 1
                if (windowFill == windowSamples) {
                    onEnergyWindowLocked(sqrt(windowSquareSum / windowFill))
                    windowSquareSum = 0.0
                    windowFill = 0
                }
            }
            historyLen = minOf(history.size, historyLen + samples.size)
            val buf = buffer ?: return
            val n = minOf(samples.size, buf.size - bufferLen)
            if (n > 0) {
                System.arraycopy(samples, 0, buf, bufferLen, n)
                bufferLen += n
            }
            samplesSinceTrigger += samples.size
            // 未被 VAD 确认的触发超时作废，按噪声处理。
            if (!confirmed && samplesSinceTrigger >= sampleRate * UNCONFIRMED_TIMEOUT_MS / 1000) {
                stopLocked()
                return
            }
            maybeLaunchLocked()
        }
    }

    /** VAD 判定开口：确认本轮预览；已扣住的字立即发布，尚未触发则现在开始。 */
    fun start() {
        synchronized(lock) {
            if (sessionDone) return
            if (activeToken == NO_TOKEN) beginLocked()
            confirmed = true
            val text = heldText ?: run {
                maybeLaunchLocked()
                return
            }
            heldText = null
            val t = activeToken
            handler.post { publish(t, text) }
        }
    }

    /** 本轮预览作废（endpoint/final/stop）；下一次开口仍可再试。 */
    fun stop() {
        synchronized(lock) { stopLocked() }
    }

    /** 本会话已出过非空文字：本轮作废，且之后不再启动。 */
    fun finishForSession() {
        synchronized(lock) {
            sessionDone = true
            stopLocked()
        }
    }

    fun isCurrent(t: Long): Boolean = synchronized(lock) { activeToken == t && token == t }

    /** 关闭预览线程。之后不再有对 recognizer 的调用。 */
    fun close() {
        finishForSession()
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

    private fun onEnergyWindowLocked(rms: Double) {
        val floor = if (noiseFloor < 0) rms.also { noiseFloor = it } else noiseFloor
        val loud = rms > maxOf(floor * ENERGY_RATIO, ENERGY_MIN_RMS)
        if (loud) {
            loudWindows += 1
            if (loudWindows == ENERGY_WINDOWS && activeToken == NO_TOKEN) beginLocked()
        } else {
            loudWindows = 0
            noiseFloor = if (rms > floor) floor * 0.95 + rms * 0.05 else rms
        }
    }

    private fun beginLocked() {
        token += 1
        activeToken = token
        confirmed = false
        heldText = null
        attemptQueued = false
        val buf = FloatArray(sampleRate * MAX_AUDIO_MS / 1000)
        val start = (historyPos - historyLen + history.size) % history.size
        for (i in 0 until historyLen) buf[i] = history[(start + i) % history.size]
        buffer = buf
        bufferLen = historyLen
        samplesSinceTrigger = 0
        maybeLaunchLocked()
    }

    private fun stopLocked() {
        if (activeToken == NO_TOKEN) return
        activeToken = NO_TOKEN
        token += 1
        confirmed = false
        heldText = null
        buffer = null
        bufferLen = 0
    }

    private fun maybeLaunchLocked() {
        if (activeToken == NO_TOKEN || attemptQueued || heldText != null) return
        val buf = buffer ?: return
        if (bufferLen >= buf.size) {
            stopLocked()
            return
        }
        attemptQueued = true
        val t = activeToken
        val pcm = buf.copyOf(bufferLen)
        handler.post { attempt(t, pcm) }
    }

    private fun attempt(t: Long, pcm: FloatArray) {
        val text = if (!isCurrent(t)) "" else NativeGuard.run("preview.decode") {
            val s = recognizer.createStream()
            try {
                // native 对带此选项的单流用 greedy 解码、不挂热词（补丁 0043），并用重空白惩罚（补丁 0044）。
                s.setOption(PREVIEW_GREEDY_OPTION, "1")
                s.setOption(PREVIEW_BLANK_PENALTY_OPTION, BLANK_PENALTY)
                s.acceptWaveform(pcm, sampleRate)
                s.acceptWaveform(FloatArray(sampleRate * TAIL_MS / 1000), sampleRate)
                s.inputFinished()
                while (recognizer.isReady(s)) recognizer.decode(s)
                recognizer.getResult(s).text
            } finally {
                s.release()
            }
        }.let { if (it is NativeResult.Ok) firstUnit(it.value) else "" }
        synchronized(lock) {
            attemptQueued = false
            if (activeToken != t) return
            if (text.isEmpty()) {
                maybeLaunchLocked()
                return
            }
            Logger.metric("kind=PREVIEW action=ready audioMs=${pcm.size * 1000L / sampleRate} confirmed=$confirmed")
            if (!confirmed) {
                heldText = text
                return
            }
        }
        publish(t, text)
    }

    companion object {
        private const val NO_TOKEN = -1L
        private const val PREVIEW_GREEDY_OPTION = "amphion.preview_greedy"
        private const val PREVIEW_BLANK_PENALTY_OPTION = "amphion.preview_blank_penalty"
        /** 预览空白惩罚：主机实测 12 时开口后 120 ms 音频即 100% 吐字（字多与实际无关）。 */
        private const val BLANK_PENALTY = "12"
        /** 历史环长度：触发时取环中音频作为预滚，含开口前的一小段。 */
        const val HISTORY_MS = 600
        const val ENERGY_WINDOW_MS = 20
        /** 连续这么多个窗高于底噪 [ENERGY_RATIO] 倍即触发（主机实测中位早于 VAD 判定 240 ms）。 */
        const val ENERGY_WINDOWS = 3
        const val ENERGY_RATIO = 4.0
        const val ENERGY_MIN_RMS = 0.002
        /** 触发后这么久 VAD 仍未判定开口，作废。 */
        const val UNCONFIRMED_TIMEOUT_MS = 800
        /** 收尾补静音时长：要覆盖含语音的块及其右上下文。 */
        const val TAIL_MS = 800
        /** 单轮预览最多使用的音频；超过仍无字即放弃，交给正式 partial。 */
        const val MAX_AUDIO_MS = 2500

        /** 预览只发第一个字；以拉丁字母或数字开头时发第一个词。 */
        fun firstUnit(text: String): String {
            val t = text.trim()
            if (t.isEmpty()) return ""
            val c = t[0]
            if (c.code < 128 && c.isLetterOrDigit()) return t.takeWhile { it.code < 128 && (it.isLetterOrDigit() || it == '\'') }
            return t.substring(0, t.offsetByCodePoints(0, 1))
        }
    }
}
