package com.amphion.asr.internal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class RestartStreamPrewarmerTest {

    private class FakeStream(val hotwords: String, val id: Int)

    /** 手动驱动的“后台线程”：任务先排队，由测试决定何时执行，模拟准备尚未完成的时序。 */
    private class Harness {
        val queue = ArrayDeque<Runnable>()
        val built = mutableListOf<FakeStream>()
        val released = mutableListOf<FakeStream>()
        var failNext = false
        val prewarmer = RestartStreamPrewarmer(
            post = { queue.addLast(it) },
            build = { hw ->
                if (failNext) {
                    failNext = false
                    null
                } else {
                    FakeStream(hw, built.size).also { built += it }
                }
            },
            release = { released += it },
        )

        fun runAll() {
            while (queue.isNotEmpty()) queue.removeFirst().run()
        }
    }

    @Test
    fun takeReturnsNullUntilPreparationFinishesThenHandsOverOnce() {
        val h = Harness()
        h.prewarmer.prepare("a")
        assertNull("准备尚未执行时走同步路径", h.prewarmer.take("a"))
        h.runAll()
        val s = h.prewarmer.take("a")
        assertSame(h.built.single(), s)
        assertNull("同一条预热流只交出一次", h.prewarmer.take("a"))
        assertEquals(emptyList<FakeStream>(), h.released)
    }

    @Test
    fun prepareIsIdempotentWhilePendingOrReady() {
        val h = Harness()
        h.prewarmer.prepare("a")
        h.prewarmer.prepare("a")
        assertEquals(1, h.queue.size)
        h.runAll()
        h.prewarmer.prepare("a")
        assertEquals("已有预热流时不再准备", 0, h.queue.size)
        assertEquals(1, h.built.size)
    }

    @Test
    fun hotwordChangeDiscardsStaleStreamAndFallsBack() {
        val h = Harness()
        h.prewarmer.prepare("old")
        h.runAll()
        assertNull("热词已变：不交出旧热词的流", h.prewarmer.take("new"))
        assertEquals(listOf(h.built.single()), h.released)
        h.prewarmer.prepare("new")
        h.runAll()
        assertEquals("new", h.prewarmer.take("new")!!.hotwords)
    }

    @Test
    fun failedPreparationAllowsRetry() {
        val h = Harness()
        h.failNext = true
        h.prewarmer.prepare("a")
        h.runAll()
        assertNull(h.prewarmer.take("a"))
        h.prewarmer.prepare("a")
        h.runAll()
        assertSame(h.built.single(), h.prewarmer.take("a"))
    }

    @Test
    fun closeReleasesReadyStreamAndStopsPreparing() {
        val h = Harness()
        h.prewarmer.prepare("a")
        h.runAll()
        h.prewarmer.close()
        h.runAll()
        assertEquals(listOf(h.built.single()), h.released)
        assertNull(h.prewarmer.take("a"))
        h.prewarmer.prepare("a")
        assertEquals("关闭后不再准备", 0, h.queue.size)
    }

    @Test
    fun closeDuringPreparationSkipsBuildOrReleasesResult() {
        // 关闭先于后台任务执行：不再创建流。
        val h = Harness()
        h.prewarmer.prepare("a")
        h.prewarmer.close()
        h.runAll()
        assertEquals(emptyList<FakeStream>(), h.built)

        // 后台正在创建时关闭：创建出的流立刻释放，不留到会话结束后。
        lateinit var g: RestartStreamPrewarmer<FakeStream>
        val built = mutableListOf<FakeStream>()
        val released = mutableListOf<FakeStream>()
        val queue = ArrayDeque<Runnable>()
        g = RestartStreamPrewarmer(
            post = { queue.addLast(it) },
            build = { hw -> g.close(); FakeStream(hw, 0).also { built += it } },
            release = { released += it },
        )
        g.prepare("a")
        while (queue.isNotEmpty()) queue.removeFirst().run()
        assertEquals(built, released)
        assertNull(g.take("a"))
    }
}
