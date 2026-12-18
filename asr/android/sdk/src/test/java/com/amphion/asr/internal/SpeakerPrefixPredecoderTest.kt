package com.amphion.asr.internal

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SpeakerPrefixPredecoderTest {
    private class FakeStream(var samples: Int)

    private class Harness(val autoRun: Boolean = true) {
        val queue = ArrayDeque<Runnable>()
        val released = mutableListOf<FakeStream>()
        var decodeCalls = 0
        val extendCalls = mutableListOf<Int>()
        var failExtend = false
        val predecoder = SpeakerPrefixPredecoder<FakeStream>(
            post = { if (autoRun) it.run() else queue.addLast(it) },
            decode = { samples, _ -> decodeCalls++; SpeakerPrefixPredecoder.Prepared(FakeStream(samples.size), samples.size / 10_240) },
            extendDecode = { stream, samples ->
                extendCalls += samples.size
                if (failExtend) null else { stream.samples += samples.size; samples.size / 10_240 }
            },
            release = { released += it },
        )
        fun runAll() { while (queue.isNotEmpty()) queue.removeFirst().run() }
    }

    private fun pcm(n: Int) = FloatArray(n) { (it % 251).toFloat() }

    @Test
    fun handsOverPreparedStreamWhenInputIsThePrefixHead() {
        val h = Harness()
        val prefix = pcm(64_000)
        h.predecoder.start(origin = 7, prefix = prefix.copyOfRange(0, 40_000), hotwords = "hw")
        val taken = h.predecoder.take(origin = 7, prefix = prefix, hotwords = "hw", waitMs = 100)
        assertNotNull(taken)
        assertEquals(40_000, taken!!.sampleCount)
        assertEquals(3, taken.decodes)
        assertEquals(emptyList<FakeStream>(), h.released)
        assertNull("只交出一次", h.predecoder.take(7, prefix, "hw", 100))
    }

    @Test
    fun mismatchedContentHotwordsOrOriginFallBackAndRelease() {
        for (case in listOf("content", "hotwords", "origin", "longer")) {
            val h = Harness()
            val prefix = pcm(64_000)
            h.predecoder.start(7, prefix.copyOfRange(0, 40_000), "hw")
            val other = prefix.copyOf().also { it[100] = -1f }
            val taken = when (case) {
                "content" -> h.predecoder.take(7, other, "hw", 100)
                "hotwords" -> h.predecoder.take(7, prefix, "hw2", 100)
                "origin" -> h.predecoder.take(8, prefix, "hw", 100)
                else -> h.predecoder.take(7, prefix.copyOfRange(0, 30_000), "hw", 100) // 切点早于预解码终点
            }
            assertNull(case, taken)
            assertEquals(case, 1, h.released.size)
        }
    }

    @Test
    fun discardBeforeBackgroundRunsSkipsDecode() {
        val h = Harness(autoRun = false)
        h.predecoder.start(1, pcm(40_000), "hw")
        h.predecoder.discard()
        h.runAll()
        assertEquals(0, h.decodeCalls)
        assertEquals(emptyList<FakeStream>(), h.released)
    }

    @Test
    fun discardAfterCompletionReleasesOnceAndStartsFreshNextTime() {
        val h = Harness()
        h.predecoder.start(1, pcm(40_000), "hw")
        h.predecoder.discard()
        assertEquals(1, h.released.size)
        h.predecoder.discard()
        assertEquals("重复放弃不重复释放", 1, h.released.size)
        h.predecoder.start(1, pcm(20_000), "hw")
        assertNotNull(h.predecoder.take(1, pcm(40_000), "hw", 100))
    }

    @Test
    fun timeoutAbandonsAndBackgroundReleasesLateResult() {
        val entered = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        val released = mutableListOf<FakeStream>()
        var worker: Thread? = null
        val p = SpeakerPrefixPredecoder<FakeStream>(
            post = { r -> worker = thread { r.run() } },
            decode = { s, _ -> entered.countDown(); proceed.await(2, TimeUnit.SECONDS); SpeakerPrefixPredecoder.Prepared(FakeStream(s.size), 1) },
            extendDecode = { _, _ -> error("no extension in this case") },
            release = { synchronized(released) { released += it } },
        )
        p.start(1, pcm(40_000), "hw")
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        assertNull("后台未完成且超时：放弃，调用方从头解码", p.take(1, pcm(64_000), "hw", waitMs = 50))
        proceed.countDown()
        worker!!.join(2_000)
        assertEquals("迟到的结果由后台释放", 1, synchronized(released) { released.size })
    }

    @Test
    fun takeWaitsForInFlightBackgroundDecode() {
        val proceed = CountDownLatch(1)
        var worker: Thread? = null
        val p = SpeakerPrefixPredecoder<FakeStream>(
            post = { r -> worker = thread { r.run() } },
            decode = { s, _ -> proceed.await(2, TimeUnit.SECONDS); SpeakerPrefixPredecoder.Prepared(FakeStream(s.size), 2) },
            extendDecode = { _, _ -> error("no extension in this case") },
            release = { error("must not release a stream that is handed over") },
        )
        p.start(1, pcm(40_000), "hw")
        thread { Thread.sleep(50); proceed.countDown() }
        val taken = p.take(1, pcm(64_000), "hw", waitMs = 2_000)
        worker!!.join(2_000)
        assertEquals(2, taken!!.decodes)
    }

    /** 机主掉分后又回来、再掉分：只把新增的一段补喂进同一条流，交出时覆盖到延长后的前缀，解码次数累加。 */
    @Test
    fun extendFeedsOnlyTheNewTailAndHandsOverTheWholePrefix() {
        val h = Harness()
        val prefix = pcm(88_000)
        h.predecoder.start(1, prefix.copyOfRange(0, 40_000), "hw")
        assertTrue(h.predecoder.extend(1, prefix.copyOfRange(0, 56_000), "hw"))
        assertEquals(56_000, h.predecoder.coveredSamples())
        val taken = h.predecoder.take(1, prefix, "hw", 100)!!
        assertEquals(listOf(16_000), h.extendCalls)
        assertEquals(1, h.decodeCalls)
        assertEquals(56_000, taken.sampleCount)
        assertEquals(56_000, taken.stream.samples)
        assertEquals(40_000 / 10_240 + 16_000 / 10_240, taken.decodes)
        assertEquals(emptyList<FakeStream>(), h.released)
    }

    /** 不是同一段的延长（开头不同、不更长、换了句子或热词）不动；交出时按原预解码核对。 */
    @Test
    fun extendIgnoresAnythingThatIsNotAContinuation() {
        val h = Harness()
        val prefix = pcm(88_000)
        h.predecoder.start(1, prefix.copyOfRange(0, 40_000), "hw")
        val other = prefix.copyOf().also { it[100] = -1f }
        assertFalse(h.predecoder.extend(1, other.copyOfRange(0, 56_000), "hw"))
        assertFalse(h.predecoder.extend(1, prefix.copyOfRange(0, 40_000), "hw"))
        assertFalse(h.predecoder.extend(2, prefix.copyOfRange(0, 56_000), "hw"))
        assertFalse(h.predecoder.extend(1, prefix.copyOfRange(0, 56_000), "hw2"))
        assertEquals(emptyList<Int>(), h.extendCalls)
        assertEquals(40_000, h.predecoder.take(1, prefix, "hw", 100)!!.sampleCount)
    }

    /** 延长还在排队时放弃：排队的任务跳过解码，并由它收尾时释放流，只释放一次。 */
    @Test
    fun discardWhileExtensionIsQueuedReleasesExactlyOnce() {
        val h = Harness(autoRun = false)
        val prefix = pcm(88_000)
        h.predecoder.start(1, prefix.copyOfRange(0, 40_000), "hw")
        h.runAll()
        assertTrue(h.predecoder.extend(1, prefix.copyOfRange(0, 56_000), "hw"))
        h.predecoder.discard()
        assertEquals("还有排队任务时不在放弃方释放", emptyList<FakeStream>(), h.released)
        h.runAll()
        assertEquals(emptyList<Int>(), h.extendCalls)
        assertEquals(1, h.released.size)
    }

    /** 延长失败：流作废并释放，提交时取不到，调用方从头解码。 */
    @Test
    fun failedExtensionFallsBackToDecodingFromScratch() {
        val h = Harness()
        val prefix = pcm(88_000)
        h.predecoder.start(1, prefix.copyOfRange(0, 40_000), "hw")
        h.failExtend = true
        assertTrue(h.predecoder.extend(1, prefix.copyOfRange(0, 56_000), "hw"))
        assertEquals(1, h.released.size)
        assertNull(h.predecoder.take(1, prefix, "hw", 100))
        assertEquals(1, h.released.size)
    }
}
