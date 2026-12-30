package com.amphion.asr.internal

import kotlin.math.roundToLong
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * 安卓端语音进行中的投机 final 打分组件。
 *
 * 安卓的 final 分数 = 滑窗多窗 embedding 取 max（[SpeakerVerifier.segmentScore] 口径）。
 * 本组件在语音进行中与语音结束后的 vadEnd 等待期，把端点时同步现算的各窗 embedding
 * 提前算好缓存；端点 [SpeakerVerifier.segmentScore]/[segmentScoreAny] 经
 * [windowEmbedding] 取窗：缓存命中（窗 PCM 逐位一致）复用，未命中按原路径现算。
 * 发布的分数仍是同一组窗、同一 extractor、同一模板取 max——分数语义零变化。
 *
 * 并发约束（缺陷 #98：两路 8 线程 ONNX 争抢引发 5x 尖峰）：所有窗 embedding 计算都在
 * [scoreLock] 内串行执行，与本会话 decoder 线程上的滑窗打分互斥；后台任务为单线程。
 * 换代（utterance 缓冲清空，[fallbackEpoch] 递增）后旧代任务立即停止，结果不再写入。
 */
internal class SpeakerFinalScoreSpeculator(
    private val sampleRate: Int,
    private val winSamples: Int,
    private val hopSamples: Int,
    private val scoreLock: Any,
    private val extractEmbedding: (FloatArray) -> FloatArray?,
    private val onMetric: (String) -> Unit = {},
) {
    private val cache = SpeakerWindowEmbeddingCache()
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "asr-speaker-speculation").apply { isDaemon = true }
    }

    @Volatile
    private var closed = false

    @Volatile
    private var currentEpoch = -1L

    @Volatile
    private var lastSubmitSample = -1L

    @Volatile
    private var intervalSamples = SpeakerSpeculationPolicy.defaultIntervalSamples(
        sampleRate, hopSamples)

    @Volatile
    private var lastRefreshCostMs = 0.0

    @Volatile
    private var perWindowMs = SpeakerSpeculationPolicy.DEFAULT_PER_WINDOW_MS

    // 最近一次刷新覆盖到的窗终点（快照坐标系；缓冲未裁剪时与当前缓冲前缀对齐）。
    // 0 表示缓冲起点已覆盖（首代提交时即可从头预热）。
    @Volatile
    private var coveredEnd = 0L

    private val refreshGeneration = AtomicLong(0)
    private val consumeLookups = AtomicLong(0)
    private val consumeHits = AtomicLong(0)

    /** 缓冲换代：清缓存并重置调度坐标。旧代在途任务按代号中止。 */
    fun invalidate(epoch: Long) {
        synchronized(scoreLock) {
            if (currentEpoch == epoch) return
            currentEpoch = epoch
            cache.clear()
            lastSubmitSample = -1L
            coveredEnd = 0L
        }
    }

    /**
     * 语音进行中/静音保持期的刷新提交。`bufferLength` 是 utterance 回退缓冲当前长度，
     * `bufferProvider` 只在真正提交时取快照（避免每个 PCM 块都拼接整段缓冲），
     * `observedSample` 是缓冲时钟（用于自适应间隔）。满足间隔与预算时入队一轮刷新。
     */
    fun maybeSubmitRefresh(bufferLength: Int, bufferProvider: () -> FloatArray, epoch: Long,
        observedSample: Long, speechActive: Boolean, reason: String) {
        if (closed || bufferLength <= 0) return
        invalidate(epoch)
        if (speechActive) {
            if (lastSubmitSample >= 0 && observedSample - lastSubmitSample < intervalSamples) {
                return
            }
        } else {
            // vadEnd 等待期：保持缓存完整（每可新算一窗提交一次），无间隔限制。
            if (!SpeakerSpeculationPolicy.shouldKeepUp(
                    bufferLength.toLong() - coveredEnd, hopSamples.toLong())
            ) return
        }
        val newWindows = ((bufferLength.toLong() - coveredEnd.coerceAtMost(bufferLength.toLong())) /
            hopSamples).toInt().coerceAtLeast(1)
        if (newWindows <= 0) return
        lastSubmitSample = observedSample
        val snapshot = bufferProvider().copyOf()
        if (snapshot.isEmpty()) return
        val generation = refreshGeneration.incrementAndGet()
        executor.execute {
            refreshBuffer(snapshot, epoch, generation, reason)
        }
    }

    private fun refreshBuffer(snapshot: FloatArray, epoch: Long, generation: Long,
        reason: String) {
        val startedAtMs = System.nanoTime()
        // 单批预算：最多现算 maxWindowsPerTask 个未命中窗；剩余窗由后续提交继续补算，
        // 端点未命中窗按原路径现算兜底。已缓存窗只做廉价校验和查找，不占预算。
        var budget = SpeakerSpeculationPolicy.maxWindowsPerTask(perWindowMs)
        var computed = 0
        var start = 0
        var covered = coveredEnd.coerceAtMost(snapshot.size.toLong())
        while (start + winSamples <= snapshot.size) {
            if (closed || currentEpoch != epoch || refreshGeneration.get() != generation) return
            val length = winSamples.coerceAtMost(snapshot.size - start)
            val checksum = windowChecksum(snapshot, start, length)
            val cached = cache.lookup(epoch, start, length, checksum)
            if (cached != null) {
                covered = (start + winSamples).toLong()
                start += hopSamples
                continue
            }
            val slice = snapshot.copyOfRange(start, start + length)
            val embedding = synchronized(scoreLock) { extractEmbedding(slice) }
            if (embedding != null) {
                computed++
                budget--
                if (currentEpoch == epoch) {
                    cache.put(epoch, start, length, checksum, embedding)
                }
                covered = (start + winSamples).toLong()
                if (budget <= 0) break
            }
            start += hopSamples
        }
        coveredEnd = covered
        if (computed > 0) {
            val costMs = (System.nanoTime() - startedAtMs) / 1_000_000.0
            perWindowMs = costMs / computed
            lastRefreshCostMs = costMs
            intervalSamples = SpeakerSpeculationPolicy.intervalSamples(
                sampleRate, hopSamples, costMs, perWindowMs)
            onMetric(
                "kind=SPEAKER_FINAL_SCORE phase=speculated reason=$reason " +
                    "pcmMs=${snapshot.size * 1000L / sampleRate} windows=$computed " +
                    "inferMs=${costMs.roundToLong()}",
            )
        }
    }

    /**
     * 仅查投机缓存（decoder 线程）：命中返回 embedding 并记入 hits，未命中返回 null，
     * 交给 [SpeakerVerifier] 对全部未命中窗按上限均匀抽样后再现算，避免全量同步退化。
     */
    fun cachedWindowEmbedding(buffer: FloatArray, epoch: Long, start: Int): FloatArray? {
        invalidate(epoch)
        consumeLookups.incrementAndGet()
        val length = winSamples.coerceAtMost((buffer.size - start).coerceAtLeast(0))
        if (length <= 0) return null
        val checksum = windowChecksum(buffer, start, length)
        cache.lookup(epoch, start, length, checksum)?.let {
            consumeHits.incrementAndGet()
            return it
        }
        return null
    }

    /**
     * 消费路径（decoder 线程）：返回窗 [start, start+winSamples) 的 embedding。
     * 缓存按内容校验命中；未命中按原路径现算（同一 extractor 调用）并回填缓存。
     */
    fun windowEmbedding(buffer: FloatArray, epoch: Long, start: Int): FloatArray? {
        invalidate(epoch)
        consumeLookups.incrementAndGet()
        val length = winSamples.coerceAtMost((buffer.size - start).coerceAtLeast(0))
        if (length <= 0) return null
        val checksum = windowChecksum(buffer, start, length)
        cache.lookup(epoch, start, length, checksum)?.let {
            consumeHits.incrementAndGet()
            return it
        }
        val slice = buffer.copyOfRange(start, start + length)
        val embedding = synchronized(scoreLock) { extractEmbedding(slice) }
        if (embedding != null && currentEpoch == epoch) {
            cache.put(epoch, start, length, checksum, embedding)
        }
        return embedding
    }

    /** 消费统计快照：[lookups, cacheHits]。端点打分后记入 metric，供真机分段报告。 */
    fun consumeStatsSnapshot(): LongArray = longArrayOf(
        consumeLookups.get(), consumeHits.get(),
    )

    /** 重置消费统计（每条 final 打分前调用，保证分段数字按句隔离）。 */
    fun resetConsumeStats() {
        consumeLookups.set(0)
        consumeHits.set(0)
    }

    private fun embeddingAt(buffer: FloatArray, epoch: Long, start: Int): FloatArray? {
        val length = winSamples.coerceAtMost((buffer.size - start).coerceAtLeast(0))
        if (length <= 0) return null
        val checksum = windowChecksum(buffer, start, length)
        cache.lookup(epoch, start, length, checksum)?.let { return it }
        val slice = buffer.copyOfRange(start, start + length)
        val embedding = synchronized(scoreLock) { extractEmbedding(slice) }
        if (embedding != null && currentEpoch == epoch) {
            cache.put(epoch, start, length, checksum, embedding)
        }
        return embedding
    }

    /** 会话关闭：停止提交新任务；在途任务在窗间退出，不再写入缓存。 */
    fun close() {
        closed = true
        executor.shutdownNow()
    }

    /**
     * 等待在途刷新完成（单线程 FIFO：哨兵任务排在队尾）。测试与确定性验证用，
     * 生产路径不等待刷新。
     */
    fun awaitIdleForTest(timeoutMs: Long = 2_000): Boolean {
        if (closed) return true
        val latch = java.util.concurrent.CountDownLatch(1)
        try {
            executor.execute { latch.countDown() }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            return true
        }
        return latch.await(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)
    }
}
