package com.amphion.asr.internal

import com.amphion.asr.AsrResult
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.sin

class EffectiveSpeechBufferTest {
    private val sampleRate = 16_000

    /** 客户 #92 关麦期那种输入：整条数字静音里零星 ±1 LSB 脉冲（密度 0.24%）。 */
    private fun sparseLsbDither(count: Int): FloatArray {
        val out = FloatArray(count)
        val step = (1.0 / 0.0024).toInt()
        var index = 0
        var sign = 1
        while (index < count) {
            out[index] = sign * (1f / 32768f)
            sign = -sign
            index += step
        }
        return out
    }

    @Test
    fun vadEvidenceRetainsLowVolumeSpeechWithoutLeadingContext() {
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        val leading = FloatArray(sampleRate / 4)
        val speech = constantEnvelope((1.5 * sampleRate).toInt(), 0.002f)
        val trailing = FloatArray(sampleRate / 4)

        buffer.observe(leading)
        buffer.observe(speech)
        buffer.confirmSpeech()
        buffer.observe(trailing)

        assertArrayEquals(speech, buffer.take(), 0.0f)
    }

    @Test
    fun steadyHighEnergyToneIsRejectedWithoutVadOrAsrEvidence() {
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        val tone = FloatArray(2 * sampleRate) { index ->
            (sin(2.0 * Math.PI * 100.0 * index / sampleRate) * 0.04).toFloat()
        }

        buffer.observe(tone)

        assertEquals(0, buffer.take().size)
    }

    @Test
    fun acousticSpeechDecisionDoesNotDependOnCallerChunking() {
        val signal = varyingSpeechLike(2 * sampleRate)
        val merged = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        val framed = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)

        merged.observe(signal)
        var offset = 0
        while (offset < signal.size) {
            val size = minOf(signal.size - offset, offset % 997 + 1)
            framed.observe(signal.copyOfRange(offset, offset + size))
            offset += size
        }

        assertArrayEquals(merged.take(), framed.take(), 0.0f)
    }

    @Test
    fun tokenOnlyEndpointKeepsAudioForTheNextPublicFinal() {
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(constantEnvelope(sampleRate, 0.002f))
        // 这里要的是**独立于识别器**的证据。原先只传 asrSpeechConfirmed=true，而那来自识别器
        // 自己，现在不再能让文本发布（见 asrEvidenceAloneDoesNotPublishWithoutIndependentSupport）。
        // 生产里 VAD 检出语音时就会调它，所以补上以保持本用例原本要验证的"跨端点保留音频"。
        buffer.confirmSpeech()

        val tokenOnly = buffer.resolveFinal(publicText = "", asrSpeechConfirmed = true, isLast = false)
        assertFalse(tokenOnly.publish)
        assertEquals(0, tokenOnly.samples.size)

        buffer.observe(FloatArray(sampleRate / 50))
        buffer.observe(constantEnvelope(sampleRate / 2, 0.002f))
        val publicFinal = buffer.resolveFinal(
            publicText = "recognized",
            asrSpeechConfirmed = true,
            isLast = false,
        )

        assertTrue(publicFinal.publish)
        assertEquals((1.5 * sampleRate).toInt(), publicFinal.samples.size)
    }

    @Test
    fun shortStrictSpeechFallsBackOnlyToRealUtterancePcmWithAsrEvidence() {
        val strict = FloatArray(sampleRate)
        val utterance = FloatArray((1.5 * sampleRate).toInt())
        val minimum = utterance.size

        val fallback = selectSpeakerScoreSamples(strict, utterance, minimum, asrSpeechConfirmed = true)
        val denied = selectSpeakerScoreSamples(strict, utterance, minimum, asrSpeechConfirmed = false)
        val shortConfirmed = selectSpeakerScoreSamples(
            strict,
            FloatArray(sampleRate / 2),
            minimum,
            asrSpeechConfirmed = true,
        )
        val emptyConfirmed = selectSpeakerScoreSamples(
            FloatArray(0),
            FloatArray(0),
            minimum,
            asrSpeechConfirmed = true,
        )
        val exactStrictWithoutAsr = selectSpeakerScoreSamples(
            FloatArray(minimum),
            FloatArray(0),
            minimum,
            asrSpeechConfirmed = false,
        )
        val exactStrictWithAsr = selectSpeakerScoreSamples(
            FloatArray(minimum),
            FloatArray(0),
            minimum,
            asrSpeechConfirmed = true,
        )
        val longStrict = selectSpeakerScoreSamples(
            FloatArray(minimum + sampleRate),
            FloatArray(minimum + 2 * sampleRate),
            minimum,
            asrSpeechConfirmed = true,
        )

        assertEquals(SpeakerScoreSource.UTTERANCE, fallback.source)
        assertEquals(utterance.size, fallback.samples.size)
        assertEquals(SpeakerScoreSource.INSUFFICIENT, denied.source)
        assertEquals(0, denied.samples.size)
        assertEquals(SpeakerScoreSource.UTTERANCE, shortConfirmed.source)
        assertEquals(sampleRate / 2, shortConfirmed.samples.size)
        assertEquals(SpeakerScoreSource.INSUFFICIENT, emptyConfirmed.source)
        assertEquals(SpeakerScoreSource.INSUFFICIENT, exactStrictWithoutAsr.source)
        assertEquals(SpeakerScoreSource.STRICT, exactStrictWithAsr.source)
        assertEquals(SpeakerScoreSource.STRICT, longStrict.source)
        assertEquals(minimum + sampleRate, longStrict.samples.size)
    }

    @Test
    fun zeroMinimumScoresTheWholeRealUtteranceInsteadOfAShortStrictFragment() {
        val strict = FloatArray(sampleRate / 10)
        val utterance = FloatArray(sampleRate / 2)

        val selected = selectSpeakerScoreSamples(
            strict,
            utterance,
            minSamples = 0,
            asrSpeechConfirmed = true,
        )

        assertEquals(SpeakerScoreSource.UTTERANCE, selected.source)
        assertTrue(selected.samples === utterance)
    }

    @Test
    fun sessionMinimumConversionPreservesZeroDuration() {
        assertEquals(0, speakerScoreMinimumSamples(minSegSec = 0f, sampleRate = sampleRate))
        assertEquals(
            sampleRate + sampleRate / 2,
            speakerScoreMinimumSamples(minSegSec = 1.5f, sampleRate = sampleRate),
        )
    }

    @Test
    fun scoreSelectionDiagnosticExplainsMissingScoreWithoutTextOrIdentity() {
        val selection = SpeakerScoreSelection(FloatArray(0), SpeakerScoreSource.INSUFFICIENT)

        val diagnostic = speakerScoreSelectionDiagnostic(
            selection,
            strictSampleCount = sampleRate,
            utteranceSampleCount = sampleRate + sampleRate / 4,
            minimumSampleCount = sampleRate + sampleRate / 2,
            sampleRate = sampleRate,
            asrSpeechConfirmed = false,
        )

        assertEquals(
            "voiceprint score selection: source=insufficient effectiveSpeechMs=1000 " +
                "utterancePcmMs=1250 minimumMs=1500 asrEvidence=false",
            diagnostic,
        )
    }

    @Test
    fun asrEvidenceAloneDoesNotPublishWithoutIndependentSupport() {
        // 客户复现音频那一类输入：量化抖动级别（这里 rms=0.0001≈-80 dBFS，低于发布阈值
        // 0.0002），识别器却吐出了"嗯"。asrSpeechConfirmed 来自识别器自身，不能自证。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(constantEnvelope(2 * sampleRate, 0.0001f))

        val decision = buffer.resolveFinal(
            publicText = "嗯",
            asrSpeechConfirmed = true,
            isLast = false,
        )

        assertFalse(decision.publish)
        assertEquals(0, decision.samples.size)
    }

    @Test
    fun asrEvidenceAloneDoesNotPublishOnTheFinalFlushEither() {
        // 会话收尾那一次 flush 同样会暴露投机 token，不能因为 isLast 就放行。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(constantEnvelope(2 * sampleRate, 0.0001f))

        val decision = buffer.resolveFinal(
            publicText = "嗯",
            asrSpeechConfirmed = true,
            isLast = true,
        )

        assertFalse(decision.publish)
    }

    @Test
    fun quietFarFieldSpeechPublishesWithoutVadEvidence() {
        // 真实远场语音落在 0.01（说话人打分阈值）之下、0.0002（发布阈值）之上。实测用 0.01
        // 当发布门禁会丢掉 13.3% 的真实远场结果（丁桥 12/90、AISHELL-3 61/500），这条用例
        // 就是钉住"不能把门禁收那么紧"。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        val windowSamples = sampleRate / 50
        val levels = floatArrayOf(0.001f, 0.006f, 0.0015f, 0.008f)
        buffer.observe(
            FloatArray(sampleRate) { index ->
                val level = levels[(index / windowSamples) % levels.size]
                if (index % 16 < 8) level else -level
            },
        )

        val decision = buffer.resolveFinal(
            publicText = "远场也要发",
            asrSpeechConfirmed = true,
            isLast = false,
        )

        assertTrue(decision.publish)
    }

    @Test
    fun vadConfirmedConstantEnvelopeSpeechStillPublishes() {
        // 低音量、恒定包络的真实语音过不了 3 倍包络起伏那一关，靠原生 VAD 这条独立信号救回。
        // 实测 Silero（阈值 0.5、窗 512）在客户那段 42.2 秒近似静音上判出 0 段，不会被它绕过。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(constantEnvelope(sampleRate, 0.002f))
        buffer.confirmSpeech()

        val decision = buffer.resolveFinal(
            publicText = "低音量恒定包络",
            asrSpeechConfirmed = true,
            isLast = false,
        )

        assertTrue(decision.publish)
    }

    @Test
    fun fillerWithoutVadEvidenceIsSuppressedEvenWithAcousticSupport() {
        // 客户 #92：真人声之后的普通底噪能过 −74 dBFS 声学门禁，识别器却吐出"嗯"；VAD 全程无语音。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(varyingSpeechLike(2 * sampleRate))
        assertTrue(buffer.hasIndependentSpeechEvidence())

        val decision = buffer.resolveFinal(publicText = "嗯", asrSpeechConfirmed = true, isLast = false)

        assertFalse(decision.publish)
        assertEquals(SUPPRESS_REASON_FILLER_WITHOUT_VAD, decision.reason)
        assertEquals(0, decision.samples.size)
    }

    @Test
    fun suppressedFillerClearsTheUtteranceSoStaleVadEvidenceIsNotInherited() {
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(varyingSpeechLike(sampleRate))
        buffer.confirmSpeech()
        assertTrue(buffer.hasVadSpeechEvidence())
        // 这一句有 VAD 证据，正常发布并清空。
        assertTrue(buffer.resolveFinal(publicText = "嗯", asrSpeechConfirmed = true, isLast = false).publish)
        // 之后 40 s 底噪里被拦下的填充词不能把 run 留给下一句。
        buffer.observe(varyingSpeechLike(2 * sampleRate))
        assertFalse(buffer.resolveFinal(publicText = "嗯", asrSpeechConfirmed = true, isLast = false).publish)
        assertEquals(0, buffer.take().size)
        assertFalse(buffer.hasIndependentSpeechEvidence())
    }

    @Test
    fun vadEvidenceBelowTheQuantizationFloorIsNotEvidence() {
        // 客户 #92 第三轮：关麦后宿主仍喂音频，54 万样本里 1295 个非零、全是 ±1 LSB
        // （−116.5 dBFS）。主机复跑 silero 把这段 994/1056 个窗判成语音，于是两道门禁的前提
        // 都不成立，静音里的「嗯。」照常上屏。整个 run 都在量化噪声底以下时不认 VAD 证据。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(sparseLsbDither(3 * sampleRate))
        buffer.confirmSpeech()

        val filler = buffer.resolveFinal(publicText = "嗯。", asrSpeechConfirmed = true, isLast = false)
        assertFalse(filler.publish)
        assertEquals(SUPPRESS_REASON_NO_INDEPENDENT_EVIDENCE, filler.reason)
    }

    @Test
    fun realWordsOnDitherOnlyInputAreAlsoSuppressed() {
        // 同一条输入上识别器也会吐出实词（客户前两轮反馈过「帮我记录一下」这种形态）。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(sparseLsbDither(3 * sampleRate))
        buffer.confirmSpeech()

        val decision = buffer.resolveFinal(publicText = "帮我记录一下。", asrSpeechConfirmed = true, isLast = false)
        assertFalse(decision.publish)
        assertEquals(SUPPRESS_REASON_NO_INDEPENDENT_EVIDENCE, decision.reason)
    }

    @Test
    fun vadEvidenceJustAboveTheQuantizationFloorStillCounts() {
        // 门只拦量化噪声底以下的输入：1e-5 之上的低音量真实语音照常算 VAD 证据。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(constantEnvelope((1.5 * sampleRate).toInt(), 0.0002f))
        buffer.confirmSpeech()

        val decision = buffer.resolveFinal(publicText = "嗯。", asrSpeechConfirmed = true, isLast = false)
        assertTrue(decision.publish)
        assertEquals("", decision.reason)
    }

    @Test
    fun fillerWithVadEvidencePublishes() {
        // 真人说的"嗯"：Silero 判出语音，照常发布。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(varyingSpeechLike(sampleRate))
        buffer.confirmSpeech()

        val decision = buffer.resolveFinal(publicText = "嗯。", asrSpeechConfirmed = true, isLast = false)

        assertTrue(decision.publish)
        assertEquals("", decision.reason)
    }

    @Test
    fun shortRealWordWithoutVadEvidenceStillPublishes() {
        // 不是统一的字数门槛：有实词的短句只要有声学支撑就发布。
        val buffer = EffectiveSpeechBuffer(sampleRate, 25 * sampleRate)
        buffer.observe(varyingSpeechLike(sampleRate))

        assertTrue(buffer.resolveFinal(publicText = "好", asrSpeechConfirmed = true, isLast = false).publish)
        assertTrue(buffer.resolveFinal(publicText = "嗯好的", asrSpeechConfirmed = true, isLast = false).publish)
    }

    @Test
    fun fillerOnlyTextDefinition() {
        assertTrue(isFillerOnlyText("嗯"))
        assertTrue(isFillerOnlyText("嗯。"))
        assertTrue(isFillerOnlyText("嗯嗯"))
        assertTrue(isFillerOnlyText("呃，啊"))
        assertTrue(isFillerOnlyText("Um."))
        assertTrue(isFillerOnlyText("hmm"))
        assertFalse(isFillerOnlyText(""))
        assertFalse(isFillerOnlyText("。"))
        assertFalse(isFillerOnlyText("喂"))
        assertFalse(isFillerOnlyText("嗯好"))
        assertFalse(isFillerOnlyText("嗯嗯嗯嗯嗯"))
        assertFalse(isFillerOnlyText("ok"))
    }

    private fun constantEnvelope(size: Int, level: Float): FloatArray =
        FloatArray(size) { index -> if (index % 16 < 8) level else -level }

    private fun varyingSpeechLike(size: Int): FloatArray {
        val windowSamples = sampleRate / 50
        val levels = floatArrayOf(0.02f, 0.08f, 0.03f, 0.12f)
        return FloatArray(size) { index ->
            val level = levels[(index / windowSamples) % levels.size]
            if (index % 16 < 8) level else -level
        }
    }

    @Test
    fun suppressedLastFinalStillClosesSessionWithEmptyLast() {
        val last = suppressedFinalReplacement(isLast = true)
        assertEquals(AsrResult(text = "", isLast = true), last)
        assertEquals(null, suppressedFinalReplacement(isLast = false))
    }
}

class RecognizerResetGenerationTest {
    @Test
    fun endpointInsideChunkInvalidatesTheOldVadDecision() {
        val generation = RecognizerResetGeneration()
        val beforeDecode = generation.snapshot()

        generation.markReset()

        assertTrue(generation.changedSince(beforeDecode))
    }

    @Test
    fun ordinaryPartialKeepsTheCurrentVadDecision() {
        val generation = RecognizerResetGeneration()
        val beforeDecode = generation.snapshot()

        assertFalse(generation.changedSince(beforeDecode))
    }
}

class SpeakerPcmBuffersTest {
    @Test
    fun nativeSegmentResetDoesNotDiscardPublicUtteranceFallback() {
        val buffers = SpeakerPcmBuffers(maxSamples = 100)
        val first = FloatArray(40) { 1.0f }
        val second = FloatArray(30) { 2.0f }

        buffers.observe(first, captureSpeakerVad = true, captureFallback = true)
        buffers.clearNativeSegment()
        buffers.observe(second, captureSpeakerVad = true, captureFallback = true)

        assertEquals(30, buffers.speakerVadLength())
        assertEquals(70, buffers.fallbackSamples().size)
    }

    @Test
    fun buffersEnforceIndependentCaps() {
        val buffers = SpeakerPcmBuffers(maxSamples = 50)

        buffers.observe(FloatArray(80), captureSpeakerVad = true, captureFallback = false)
        buffers.observe(FloatArray(80), captureSpeakerVad = false, captureFallback = true)

        assertEquals(50, buffers.speakerVadLength())
        assertEquals(50, buffers.fallbackSamples().size)
    }

    @Test
    fun speakerVadTailCopiesOnlyTheRequestedSuffixAcrossParts() {
        val buffers = SpeakerPcmBuffers(maxSamples = 100)
        buffers.observe(
            FloatArray(40) { it.toFloat() },
            captureSpeakerVad = true,
            captureFallback = false,
        )
        buffers.observe(
            FloatArray(40) { (40 + it).toFloat() },
            captureSpeakerVad = true,
            captureFallback = false,
        )

        assertArrayEquals(
            FloatArray(25) { (55 + it).toFloat() },
            buffers.speakerVadTail(25),
            0.0f,
        )
        assertEquals(0, buffers.speakerVadTail(0).size)
    }
}
