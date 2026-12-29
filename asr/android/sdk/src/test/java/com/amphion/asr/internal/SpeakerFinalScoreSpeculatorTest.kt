package com.amphion.asr.internal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 投机 final 打分的确定性单测：同 PCM 同分、缓存命中免现算、换代安全、close 安全、
 * 不与 decoder 打分并发（#98 串行约束）。
 * 假 extractor 以窗首样本派生 embedding：同窗必得同向量，异窗必得异向量；
 * 并发进入直接失败。窗首样本 = (绝对样本序 % 257)，保证不同起点内容不同。
 */
class SpeakerFinalScoreSpeculatorTest {
    private class FakeExtractor {
        private var inside = false
        var callCount = 0
            private set

        /** 并发探针：测试断言 extractor 当前没有任何在途提取。 */
        fun isInside(): Boolean = inside

        /** 嵌入由窗首样本派生：同内容 → 同嵌入。 */
        fun extract(samples: FloatArray): FloatArray {
            check(!inside) { "concurrent speaker embedding extraction (two ONNX paths racing)" }
            inside = true
            try {
                callCount++
                val out = FloatArray(4)
                for (i in out.indices) {
                    out[i] = if (samples.isEmpty()) i.toFloat() else samples[0] + i
                }
                return out
            } finally {
                inside = false
            }
        }

        fun expected(samples: FloatArray): List<Float> = extract(samples).toList()
    }

    /** 内容含绝对样本序（%257）：不同窗起点内容不同、跨次构建内容一致。 */
    private fun pcm(secondCount: Int): FloatArray =
        FloatArray(secondCount * 16_000) { index -> (index % 257).toFloat() }

    private fun speculator(
        extractor: FakeExtractor,
        scoreLock: Any = Any(),
        winSamples: Int = 40_000,
        hopSamples: Int = 16_000,
    ): SpeakerFinalScoreSpeculator =
        SpeakerFinalScoreSpeculator(
            sampleRate = 16_000,
            winSamples = winSamples,
            hopSamples = hopSamples,
            scoreLock = scoreLock,
            extractEmbedding = extractor::extract,
        )

    /** 循环提交语音期刷新直至缓存覆盖到缓冲末尾（单批预算 = 每批最多数窗）。 */
    private fun warmFully(speculator: SpeakerFinalScoreSpeculator, length: Int, epoch: Long) {
        repeat(16) { round ->
            speculator.maybeSubmitRefresh(
                length, { pcm(length / 16_000) }, epoch,
                length.toLong() + round * 48_000L, true, "warmup",
            )
            assertTrue(speculator.awaitIdleForTest())
        }
    }

    @Test
    fun samePcmYieldsIdenticalWindowEmbeddingsFromCacheAndFreshCompute() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        val epoch = 7L
        warmFully(speculator, buffer.size, epoch)

        val warmed = speculator.windowEmbedding(buffer, epoch, 16_000)!!
        // 同窗同 PCM：缓存命中向量与直接现算一致（同 PCM 同分）。
        assertEquals(extractor.expected(buffer.copyOfRange(16_000, 56_000)), warmed.toList())
        // 窗内容决定向量：不同窗起点对应不同向量。
        assertNotEquals(warmed.toList(), speculator.windowEmbedding(buffer, epoch, 0)!!.toList())
    }

    @Test
    fun cachedWindowSatisfiesEndpointLookupWithoutRecompute() {
        val extractor = FakeExtractor()
        val reference = FakeExtractor() // 参照向量独立实例，不污染被测 extractor 的计数
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        val epoch = 1L
        warmFully(speculator, buffer.size, epoch)
        val before = extractor.callCount

        // 缓冲增长（追加 0.5s 尾静音）：语音区各窗与旧快照前缀对齐，必须全部命中、不再现算。
        val grown = buffer.copyOf(buffer.size + 8_000)
        for (start in 0..(grown.size - 40_000) step 16_000) {
            val emb = speculator.windowEmbedding(grown, epoch, start)
            assertEquals(
                reference.expected(grown.copyOfRange(start, start + 40_000)),
                emb!!.toList(),
            )
        }
        // 只有覆盖追加静音之后新出现的最后一窗需要现算，语音区窗全部命中缓存。
        val warmCalls = extractor.callCount - before
        assertTrue("unexpected recompute count: $warmCalls", warmCalls <= 1)
    }

    @Test
    fun epochInvalidationDiscardsCacheAndStopsOldGenerationTask() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        warmFully(speculator, buffer.size, 1L)
        assertTrue(extractor.callCount > 0)
        val callsAfterOldGeneration = extractor.callCount

        // 换代（utterance 缓冲清空）：缓存清空，旧代查询未命中 → 现算并写回旧代号。
        speculator.invalidate(2L)
        val warmed = speculator.windowEmbedding(buffer, 1L, 0)
        assertEquals(extractor.expected(buffer.copyOfRange(0, 40_000)), warmed!!.toList())
        assertTrue(extractor.callCount > callsAfterOldGeneration)
        // 新代号下重新预热，同窗在新代号下命中。
        warmFully(speculator, buffer.size, 2L)
        val fresh = speculator.windowEmbedding(buffer, 2L, 0)!!
        assertEquals(extractor.expected(buffer.copyOfRange(0, 40_000)), fresh.toList())
    }

    @Test
    fun closeStopsBackgroundWorkWithoutCrashingAndConsumeStillCorrect() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        speculator.close()
        // close 后不再提交任何任务（callCount 不因提交增长）。
        speculator.maybeSubmitRefresh(
            buffer.size, { buffer }, 1L, buffer.size.toLong(), true, "closed",
        )
        assertEquals(0, extractor.callCount)
        // 消费路径仍按原语义现算，分数不受 close 影响。
        val emb = speculator.windowEmbedding(buffer, 1L, 0)!!
        assertEquals(extractor.expected(buffer.copyOfRange(0, 40_000)), emb.toList())
    }

    @Test
    fun refreshNeverRunsConcurrentWithConsumerExtraction() {
        val extractor = FakeExtractor()
        val lock = Any()
        val speculator = speculator(extractor, scoreLock = lock)
        val buffer = pcm(10)
        val epoch = 3L
        val consumer = Thread {
            repeat(50) {
                speculator.windowEmbedding(buffer, epoch, 16_000)
            }
        }
        consumer.start()
        repeat(4) { round ->
            speculator.maybeSubmitRefresh(
                buffer.size, { buffer }, epoch,
                buffer.size.toLong() + round * 48_000L, true, "race",
            )
        }
        consumer.join(5_000)
        assertTrue(speculator.awaitIdleForTest())
        assertFalse(extractor.isInside())
    }

    @Test
    fun windowShorterThanWinFallsBackToSingleWholeWindow() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor, winSamples = 40_000)
        val buffer = pcm(2) // 32_000 < winSamples：按短段回落整段单打
        val emb = speculator.windowEmbedding(buffer, 1L, 0)
        assertEquals(extractor.expected(buffer), emb!!.toList())
    }

    @Test
    fun trailingSilenceKeepUpSubmitsOncePerHop() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        val epoch = 5L
        warmFully(speculator, buffer.size, epoch)
        // 预热覆盖到最后一个合法窗终点（160000−0.5s 尾部不足一窗）。
        val before = extractor.callCount
        // 缓冲增长不足一窗（相对最后窗终点）：不满足 keep-up，不提交。
        speculator.maybeSubmitRefresh(
            buffer.size + 4_000, { pcm(11) }, epoch, (buffer.size + 4_000).toLong(), false, "keep-up",
        )
        assertTrue(speculator.awaitIdleForTest())
        assertEquals(before, extractor.callCount)
        // 增长超过一窗：提交并补算新增窗。
        speculator.maybeSubmitRefresh(
            buffer.size + 16_000, { pcm(11) }, epoch, (buffer.size + 16_000).toLong(), false, "keep-up",
        )
        assertTrue(speculator.awaitIdleForTest())
        assertTrue(extractor.callCount > before)
    }

    @Test
    fun lookupMissesWhenChecksumOrEpochMismatch() {
        val cache = SpeakerWindowEmbeddingCache()
        val embedding = floatArrayOf(1f, 2f, 3f, 4f)
        val samples = floatArrayOf(1f, 2f, 3f, 4f)
        cache.put(1L, 0, 4, windowChecksum(samples, 0, 4), embedding)
        assertEquals(
            embedding.toList(),
            cache.lookup(1L, 0, 4, windowChecksum(samples, 0, 4))!!.toList(),
        )
        // 同长度不同内容 → 校验和不同 → 未命中。
        val other = floatArrayOf(1f, 2f, 3f, 5f)
        assertNull(cache.lookup(1L, 0, 4, windowChecksum(other, 0, 4)))
        // 代不同 → 未命中。
        assertNull(cache.lookup(2L, 0, 4, windowChecksum(samples, 0, 4)))
        // 长度不同 → 未命中。
        assertNull(cache.lookup(1L, 0, 3, windowChecksum(samples, 0, 3)))
    }

    @Test
    fun consumeStatsCountLookupsAndHits() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        val epoch = 9L
        speculator.resetConsumeStats()
        speculator.windowEmbedding(buffer, epoch, 0) // 未命中
        speculator.windowEmbedding(buffer, epoch, 0) // 命中
        assertEquals(2L, speculator.consumeStatsSnapshot()[0])
        assertEquals(1L, speculator.consumeStatsSnapshot()[1])
    }

    @Test
    fun cachedWindowEmbeddingReturnsNullOnMissWithoutInvokingExtractor() {
        val extractor = FakeExtractor()
        val speculator = speculator(extractor)
        val buffer = pcm(10)
        val epoch = 10L
        speculator.resetConsumeStats()
        assertNull(speculator.cachedWindowEmbedding(buffer, epoch, 0))
        assertEquals(0, extractor.callCount)
        assertEquals(1L, speculator.consumeStatsSnapshot()[0])
        assertEquals(0L, speculator.consumeStatsSnapshot()[1])

        val warmed = speculator.windowEmbedding(buffer, epoch, 0)!!
        val callsAfterWarm = extractor.callCount
        val hit = speculator.cachedWindowEmbedding(buffer, epoch, 0)
        assertEquals(warmed.toList(), hit!!.toList())
        assertEquals(callsAfterWarm, extractor.callCount)
        assertEquals(3L, speculator.consumeStatsSnapshot()[0])
        assertEquals(1L, speculator.consumeStatsSnapshot()[1])
    }
}
