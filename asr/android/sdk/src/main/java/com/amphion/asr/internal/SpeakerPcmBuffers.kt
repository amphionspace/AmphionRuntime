package com.amphion.asr.internal

/**
 * Keeps native-stream Speaker VAD audio separate from public-utterance fallback audio.
 *
 * A token-only native endpoint clears the first buffer after the stream reset, but the second buffer
 * must survive until a public final so two short native segments can still reach the scoring minimum.
 */
internal class SpeakerPcmBuffers(maxSamples: Int) {
    private val maximumSamples = maxSamples.coerceAtLeast(1)
    private val speakerVadParts = mutableListOf<FloatArray>()
    private val fallbackParts = mutableListOf<FloatArray>()
    private var speakerVadSampleCount = 0
    private var fallbackSampleCount = 0
    // 回退缓冲自上次清空以来观测到的样本总数，不受 maxSamples 封顶；作为投机刷新的缓冲时钟。
    private var fallbackObservedCount = 0
    // 每次清空公开句缓冲递增。投机算好的 final 窗嵌入只能在同一代缓冲上消费。
    private var fallbackEpochValue = 0L

    fun observe(samples: FloatArray, captureSpeakerVad: Boolean, captureFallback: Boolean) {
        if (captureSpeakerVad) {
            val retained = minOf(samples.size, maximumSamples - speakerVadSampleCount)
            if (retained > 0) {
                speakerVadParts += samples.copyOf(retained)
                speakerVadSampleCount += retained
            }
        }
        if (captureFallback) {
            fallbackObservedCount += samples.size
            val retained = minOf(samples.size, maximumSamples - fallbackSampleCount)
            if (retained > 0) {
                fallbackParts += samples.copyOf(retained)
                fallbackSampleCount += retained
            }
        }
    }

    fun fallbackObservedCount(): Int = fallbackObservedCount

    fun fallbackEpoch(): Long = fallbackEpochValue

    /** 回退缓冲当前样本数（不拼接内容；供投机调度做廉价判定）。 */
    fun fallbackSampleCountPublic(): Int = fallbackSampleCount

    fun speakerVadLength(): Int = speakerVadSampleCount

    fun speakerVadTail(sampleCount: Int): FloatArray {
        val retained = sampleCount.coerceIn(0, speakerVadSampleCount)
        val output = FloatArray(retained)
        var destinationEnd = retained
        for (index in speakerVadParts.indices.reversed()) {
            if (destinationEnd == 0) break
            val part = speakerVadParts[index]
            val copied = minOf(part.size, destinationEnd)
            System.arraycopy(
                part,
                part.size - copied,
                output,
                destinationEnd - copied,
                copied,
            )
            destinationEnd -= copied
        }
        return output
    }

    fun fallbackSamples(): FloatArray = concatenate(fallbackParts, fallbackSampleCount)

    fun clearNativeSegment() {
        speakerVadParts.clear()
        speakerVadSampleCount = 0
    }

    fun clearPublicUtterance() {
        fallbackParts.clear()
        fallbackSampleCount = 0
        fallbackObservedCount = 0
        fallbackEpochValue += 1
    }

    fun clearAll() {
        clearNativeSegment()
        clearPublicUtterance()
    }

    private fun concatenate(parts: List<FloatArray>, total: Int): FloatArray {
        val output = FloatArray(total)
        var offset = 0
        for (part in parts) {
            System.arraycopy(part, 0, output, offset, part.size)
            offset += part.size
        }
        return output
    }
}
