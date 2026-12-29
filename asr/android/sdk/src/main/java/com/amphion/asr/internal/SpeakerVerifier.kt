package com.amphion.asr.internal

import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractor
import kotlin.math.sqrt

/**
 * 目标说话人声纹打分器（形态A 输出门控的算法核心）。
 *
 * 严格复刻 asr/tools/speaker/ts_asr/core.py 的加固逻辑（端侧与离线评测口径一致，才能直接复用
 * 调研期标定的阈值）：
 * - 多模板注册 [enroll]：多段 raw embedding 取均值后再 L2 归一（注意：不是每段先归一再均值，
 *   两者数学不等价；core.py 用的是 raw 均值 -> 归一）
 * - 滑窗多打分：段长 >= [winSec] 时按 [winSec]/[hopSec] 滑窗，取窗内 max 余弦（overlap 段
 *   embedding 被污染时，滑窗 max 比单次打分更稳）；不足 [winSec] 时回落整段单打
 * - 余弦判定：不用 SpeakerEmbeddingManager.verify 的单次 bool，因为需要滑窗取 max
 *
 * 线程模型：实例方法只在 [SessionImpl] 的 decoder 线程串行调用。[extractor] 为 engine 级共享，
 * 每次打分都新建一个临时 OnlineStream 并在用完后 release，无跨调用状态。
 * 提供 [scoreLock] 时（会话内投机刷新与 decoder 打分共用一把锁），所有单次 embedding
 * 提取都在锁内串行，避免两路 ONNX 并发争抢（缺陷 #98）。
 *
 * @param scoreLock 会话内声纹提取串行锁；null = 不加锁（单测或无投机场景）。
 */
internal class SpeakerVerifier(
    private val extractor: SpeakerEmbeddingExtractor,
    private val sampleRate: Int,
    private val winSec: Float,
    private val hopSec: Float,
    private val scoreLock: Any? = null,
) {

    /**
     * 对一段语音打目标说话人余弦相似度。
     *
     * ASR 已确认的 public final 即使短于严格评分门槛也尝试提取 embedding；短句精度风险由业务
     * 根据原始分数和自己的阈值承担。仅 extractor 在技术上尚未 ready 时返回 null。
     *
     * @param windowEmbedding 可选的窗嵌入解析器（投机缓存）：入参 (整段 PCM, 窗起点)，
     *   返回窗 [起点, 起点+nWin) 的 embedding；未命中时内部按原路径现算。命中与未命中
     *   给出同一组窗同一 extractor 的 embedding，分数语义不变。
     */
    private fun slidingWindowStarts(sampleCount: Int, nWin: Int, nHop: Int): List<Int> {
        if (sampleCount < nWin || nWin <= 0 || nHop <= 0) return emptyList()
        val starts = ArrayList<Int>((sampleCount - nWin) / nHop + 2)
        var lastStart = 0
        var start = 0
        while (start + nWin <= sampleCount) {
            starts += start
            lastStart = start
            start += nHop
        }
        val trailingStart = sampleCount - nWin
        if (trailingStart > lastStart) starts += trailingStart
        return starts
    }

    fun segmentScore(samples: FloatArray, targetEmb: FloatArray,
        windowEmbedding: ((FloatArray, Int) -> FloatArray?)? = null): Float? =
        evaluateSlidingWindows(samples, listOf(targetEmb), windowEmbedding)

    /**
     * 对一个实时滑窗打分。与 [segmentScore] 的“多窗取 max”不同，这里表示当前窗口本身是否像目标人，
     * 用于目标说话人离场检测。
     */
    fun windowScore(samples: FloatArray, targetEmb: FloatArray): Float? {
        val emb = extract(samples) ?: return null
        return cosine(emb, targetEmb)
    }

    /**
     * 多模板打分（缺陷 #97）：同一人不同距离/信道的嵌入差异很大，注册时合并质心会稀释判别力。
     * 对每个注册模板取最大相似度，与 [segmentScore] 的滑窗口径一致。
     */
    fun segmentScoreAny(samples: FloatArray, targetEmbs: List<FloatArray>,
        windowEmbedding: ((FloatArray, Int) -> FloatArray?)? = null): Float? {
        if (targetEmbs.isEmpty()) return null
        return evaluateSlidingWindows(samples, targetEmbs, windowEmbedding)
    }

    private fun evaluateSlidingWindows(
        samples: FloatArray,
        targetEmbs: List<FloatArray>,
        windowEmbedding: ((FloatArray, Int) -> FloatArray?)?,
    ): Float? {
        val nWin = (winSec * sampleRate).toInt()
        val nHop = (hopSec * sampleRate).toInt().coerceAtLeast(1)

        // 不够一个完整滑窗时仍使用整段真实 PCM 单次打分。
        if (samples.size < nWin) {
            val emb = extract(samples) ?: return null
            return targetEmbs.maxOf { cosine(emb, it) }
        }

        val starts = slidingWindowStarts(samples.size, nWin, nHop)
        var best = Float.NEGATIVE_INFINITY
        val uncached = ArrayList<Int>()
        for (st in starts) {
            val cached = windowEmbedding?.invoke(samples, st) ?: lookupMemo(samples, st, nWin)
            if (cached != null) {
                best = maxOf(best, targetEmbs.maxOf { cosine(cached, it) })
            } else {
                uncached += st
            }
        }

        // 未命中的窗上限封顶均匀抽样（必含首窗与末窗），避免低算力设备长句末同步现算二十余窗卡死尾包。
        val toCompute = sampleWindowStarts(uncached, MAX_UNCACHED_SLIDING_WINDOWS)
        for (st in toCompute) {
            val emb = extract(samples.copyOfRange(st, st + nWin))
            if (emb != null) {
                best = maxOf(best, targetEmbs.maxOf { cosine(emb, it) })
            }
        }
        if (best != Float.NEGATIVE_INFINITY) return best

        // 兜底（理论不触发）：整段单打
        val emb = extract(samples) ?: return null
        return targetEmbs.maxOf { cosine(emb, it) }
    }

    private fun lookupMemo(samples: FloatArray, start: Int, length: Int): FloatArray? {
        val key = windowChecksum(samples, start, length)
        synchronized(memo) {
            memo[key]?.takeIf { it.length == length }?.let {
                memoHits.incrementAndGet()
                return it.embedding
            }
        }
        return null
    }

    /** 多模板窗口打分，口径同 [windowScore]。 */
    fun windowScoreAny(samples: FloatArray, targetEmbs: List<FloatArray>): Float? {
        if (targetEmbs.isEmpty()) return null
        if (targetEmbs.size == 1) return windowScore(samples, targetEmbs[0])
        val emb = extract(samples) ?: return null
        return targetEmbs.maxOf { cosine(emb, it) }
    }

    /**
     * 按 PCM 内容记忆的 embedding（键 = 长度 + FNV-1a 64 校验和，与窗缓存同一口径）。
     * 同一段 PCM 经同一 extractor 给出同一 embedding，所以命中与现算分数逐位一致；
     * 换人判定反复给同一批候选窗打分、切分后前缀整句重打分都靠它免去重算。
     */
    private class Memo(val length: Int, val embedding: FloatArray)

    private val memo = object : LinkedHashMap<Long, Memo>(MEMO_CAPACITY, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Long, Memo>?): Boolean =
            size > MEMO_CAPACITY
    }
    private val memoHits = java.util.concurrent.atomic.AtomicLong()
    private val memoMisses = java.util.concurrent.atomic.AtomicLong()

    /** 记忆命中/现算次数快照：[hits, misses]。 */
    internal fun memoStats(): LongArray = longArrayOf(memoHits.get(), memoMisses.get())

    /** 单次 embedding 提取；提供 scoreLock 时串行执行（与投机刷新互斥）。 */
    private fun extract(samples: FloatArray): FloatArray? {
        val key = windowChecksum(samples, 0, samples.size)
        synchronized(memo) {
            memo[key]?.takeIf { it.length == samples.size }?.let {
                memoHits.incrementAndGet()
                return it.embedding
            }
        }
        memoMisses.incrementAndGet()
        val lock = scoreLock
        val embedding = if (lock == null) {
            extractEmbedding(extractor, samples, sampleRate)
        } else {
            synchronized(lock) { extractEmbedding(extractor, samples, sampleRate) }
        } ?: return null
        synchronized(memo) { memo[key] = Memo(samples.size, embedding) }
        return embedding
    }

    /** 投机刷新（后台线程）取单窗 embedding 的入口：与 decoder 打分共用 scoreLock 串行。 */
    internal fun extractEmbeddingForSpeculation(samples: FloatArray): FloatArray? =
        extract(samples)

    internal companion object {
        /** 记忆容量：约覆盖 25 s 整句的 2.5 s/1 s 窗与换人判定的候选窗，每条只占一个 embedding。 */
        const val MEMO_CAPACITY = 256
        /** 单句未命中缓存时，句末最多现算的滑窗数（等距均匀抽样并必含首尾，避免长句阻塞尾包）。 */
        const val MAX_UNCACHED_SLIDING_WINDOWS = 4

        internal fun sampleWindowStarts(starts: List<Int>, maxCount: Int): List<Int> {
            if (maxCount <= 0 || starts.isEmpty()) return emptyList()
            if (starts.size <= maxCount) return starts
            if (maxCount == 1) return listOf(starts.first())
            val out = ArrayList<Int>(maxCount)
            val lastIdx = starts.size - 1
            for (i in 0 until maxCount) {
                val idx = (i * lastIdx + (maxCount - 1) / 2) / (maxCount - 1)
                val valAt = starts[idx]
                if (out.isEmpty() || out.last() != valAt) out += valAt
            }
            return out
        }

        /**
         * 多模板注册：多段 raw embedding 取均值并 L2 归一。供 [SpeakerEnroller] 复用。
         *
         * @throws IllegalArgumentException segments 为空，或所有段都太短无法提 embedding
         */
        fun enroll(
            extractor: SpeakerEmbeddingExtractor,
            segments: List<FloatArray>,
            sampleRate: Int,
        ): FloatArray {
            require(segments.isNotEmpty()) { "enroll() needs at least 1 segment" }
            val dim = extractor.dim()
            val mean = FloatArray(dim)
            var count = 0
            for (seg in segments) {
                val emb = extractEmbedding(extractor, seg, sampleRate) ?: continue
                // raw 累加（与 core.py 一致：均值后再归一，而非每段先归一）
                val n = minOf(dim, emb.size)
                for (i in 0 until n) mean[i] += emb[i]
                count++
            }
            require(count > 0) {
                "enroll() failed: all ${segments.size} segment(s) too short to extract embedding"
            }
            val denom = count.toFloat()
            for (i in 0 until dim) mean[i] = mean[i] / denom
            return l2Normalize(mean)
        }

        /** 提单段 embedding（raw，未归一）；段太短导致 extractor 未 ready 时返回 null。 */
        private fun extractEmbedding(
            extractor: SpeakerEmbeddingExtractor,
            samples: FloatArray,
            sampleRate: Int,
        ): FloatArray? {
            val stream = extractor.createStream()
            return try {
                stream.acceptWaveform(samples, sampleRate)
                stream.inputFinished()
                if (!extractor.isReady(stream)) null else extractor.compute(stream)
            } finally {
                stream.release()
            }
        }

        /** 余弦相似度。两入参均不要求预先归一，分母含两者 L2 范数（与 core.py cosine 一致）。 */
        fun cosine(a: FloatArray, b: FloatArray): Float {
            val n = minOf(a.size, b.size)
            var dot = 0f
            var na = 0f
            var nb = 0f
            for (i in 0 until n) {
                dot += a[i] * b[i]
                na += a[i] * a[i]
                nb += b[i] * b[i]
            }
            val denom = (sqrt(na.toDouble()) * sqrt(nb.toDouble())).toFloat() + 1e-9f
            return dot / denom
        }

        /** L2 归一（加 1e-9 防零除，与 core.py _l2_normalize 一致）。 */
        fun l2Normalize(v: FloatArray): FloatArray {
            var s = 0f
            for (x in v) s += x * x
            val norm = sqrt(s.toDouble()).toFloat() + 1e-9f
            val out = FloatArray(v.size)
            for (i in v.indices) out[i] = v[i] / norm
            return out
        }
    }
}
