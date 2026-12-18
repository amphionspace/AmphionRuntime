package com.amphion.asr.internal

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 换人切分的前缀预解码（与鸿蒙 `startSpeakerTurnPrefixPreparationAsync` /
 * `extendSpeakerTurnPrefixPreparationAsync` 同一思路）。
 *
 * 判出换人后，[SessionImpl] 要在一条新流上把本句前缀从头重新解码，期间 decoder 线程停住，切分越多
 * 积压越大。这里在第一次出现带语音的低分窗口时，就在后台线程上把“安全前缀”（最后一次确认机主的
 * 窗口之前）先喂进一条新流并解完所有就绪块；真正切分时只需补喂 `[已预解码, 切点)` 这一段再补尾。
 * 机主掉分后又回来、之后再掉分时安全前缀只会变长：[extend] 只把新增的一段补喂进同一条流，不从头重解。
 *
 * 等价性：流式特征与分块解码只取决于累计喂入的样本，分几次喂与一次喂入解出同一串块，解码次数照常累加；
 * 补尾规划器再预先计入后台已做的解码次数（[FinalTailFlushPlanner.recordPriorDecodes]），补的静音与完成
 * 判定也与从头解码相同。延长前先核对新前缀的开头就是已喂入的那段；交出前按 样本数 + FNV-1a 校验和
 * + 热词 核对预解码的输入就是本次前缀的开头，任何一项对不上都不交出，调用方照常从头解码。
 *
 * 线程：[start]/[extend]/[take]/[discard] 只在 decoder 线程调用；[decode]/[extendDecode] 在 [post] 提交的
 * 后台线程上按提交顺序执行。后台结果与“放弃”之间用作业对象上的锁交接：放弃时还有在途或排队的任务，
 * 由它们收尾时释放；否则由放弃方释放；流只释放一次。
 */
internal class SpeakerPrefixPredecoder<S : Any>(
    private val post: (Runnable) -> Unit,
    private val decode: (samples: FloatArray, hotwords: String) -> Prepared<S>?,
    private val extendDecode: (stream: S, samples: FloatArray) -> Int?,
    private val release: (S) -> Unit,
) {
    /** 后台解码产物：已喂入前缀并解完就绪块的流，及其间做过的解码次数。 */
    class Prepared<S>(val stream: S, val decodes: Int)

    /** 交给切分提交的结果：流、已喂入的前缀样本数、补尾前已做的解码次数。 */
    class Taken<S>(val stream: S, val sampleCount: Int, val decodes: Int, val waitMs: Long)

    /**
     * [sampleCount]/[checksum]/[last] 只在 decoder 线程读写，表示已提交（含在途）的前缀；
     * 其余字段由后台任务与放弃方在锁内交接。
     */
    private class Job<S>(val origin: Long, val hotwords: String, var sampleCount: Int, var checksum: Long) {
        var last = CountDownLatch(1)
        var stream: S? = null
        var decodes = 0
        var failed = false
        var abandoned = false
        var pending = 1
    }

    private var job: Job<S>? = null

    /** 本句是否已有预解码（在途或已完成）。 */
    fun isActive(): Boolean = job != null

    /** 本句预解码已提交覆盖的前缀样本数（含在途的延长）；没有时为 0。 */
    fun coveredSamples(): Int = job?.sampleCount ?: 0

    /** 本句（[origin]）还没有预解码时，按 [prefix] 在后台启动一次。[prefix] 交由本对象持有，调用方不得再改。 */
    fun start(origin: Long, prefix: FloatArray, hotwords: String) {
        if (job != null || prefix.isEmpty()) return
        val j = Job<S>(origin, hotwords, prefix.size, windowChecksum(prefix, 0, prefix.size))
        job = j
        val done = j.last
        post(Runnable {
            val built = if (synchronized(j) { j.abandoned }) null else decode(prefix, hotwords)
            complete(j, done) {
                if (built == null) {
                    j.failed = true
                } else {
                    j.stream = built.stream
                    j.decodes = built.decodes
                }
            }
        })
    }

    /**
     * 本句已有预解码、且 [prefix] 是它的延长（同一句、同热词、开头就是已喂入的那段、更长）时，在后台把新增的
     * 一段补喂进同一条流；否则不动并返回 false（提交时自会核对，对不上就从头解码）。
     */
    fun extend(origin: Long, prefix: FloatArray, hotwords: String): Boolean {
        val j = job ?: return false
        if (j.origin != origin || j.hotwords != hotwords || prefix.size <= j.sampleCount ||
            windowChecksum(prefix, 0, j.sampleCount) != j.checksum
        ) {
            return false
        }
        val extra = prefix.copyOfRange(j.sampleCount, prefix.size)
        j.sampleCount = prefix.size
        j.checksum = windowChecksum(prefix, 0, prefix.size)
        val done = CountDownLatch(1)
        j.last = done
        synchronized(j) { j.pending += 1 }
        post(Runnable {
            val stream = synchronized(j) { if (j.abandoned || j.failed) null else j.stream }
            val added = if (stream == null) null else extendDecode(stream, extra)
            complete(j, done) {
                if (stream != null) {
                    if (added == null) j.failed = true else j.decodes += added
                }
            }
        })
        return true
    }

    /**
     * 切分提交时取用：[prefix] 是本次要解码的整段前缀（processed PCM）。预解码的输入必须恰好是它的开头、
     * 热词与句子一致，才等后台（含在途延长）完成（至多 [waitMs]）并交出；否则放弃，返回 null。
     */
    fun take(origin: Long, prefix: FloatArray, hotwords: String, waitMs: Long): Taken<S>? {
        val j = job ?: return null
        job = null
        val matches = j.origin == origin && j.hotwords == hotwords && j.sampleCount <= prefix.size &&
            windowChecksum(prefix, 0, j.sampleCount) == j.checksum
        if (!matches) {
            abandon(j)
            return null
        }
        val startNs = System.nanoTime()
        // 后台按提交顺序执行：最后一个任务完成即全部完成。
        val finished = try {
            j.last.await(waitMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!finished) {
            abandon(j)
            return null
        }
        var decodes = 0
        val handed = synchronized(j) {
            j.abandoned = true
            decodes = j.decodes
            if (j.failed) null else j.stream.also { j.stream = null }
        } ?: return null
        return Taken(handed, j.sampleCount, decodes, (System.nanoTime() - startNs) / 1_000_000L)
    }

    /** 放弃本句的预解码（句子结束、换句重置、会话关闭）。 */
    fun discard() {
        val j = job ?: return
        job = null
        abandon(j)
    }

    private fun abandon(j: Job<S>) {
        val leftover = synchronized(j) {
            j.abandoned = true
            if (j.pending == 0) j.stream.also { j.stream = null } else null
        }
        leftover?.let(release)
    }

    /** 后台任务收尾：锁内记账；本句已放弃或已失败时把流交出释放（之后的任务看到空流直接跳过）。 */
    private fun complete(j: Job<S>, done: CountDownLatch, update: () -> Unit) {
        var orphan: S? = null
        synchronized(j) {
            update()
            j.pending -= 1
            if (j.abandoned || j.failed) {
                orphan = j.stream
                j.stream = null
            }
        }
        orphan?.let(release)
        done.countDown()
    }
}
