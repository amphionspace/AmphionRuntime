package com.amphion.asr.internal

import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong

/**
 * 语音进行中投机窗嵌入刷新的调度策略（纯函数，确定性单测覆盖）。
 *
 * Android 的 final 分数是滑窗多窗取 max：每窗成本固定（winSec×实测系数），与鸿蒙
 * "整句一次嵌入、成本随句长线性增长"不同。因此单次刷新成本 = 新增窗数 × 单窗耗时，
 * 由刷新间隔自然封顶；预算门把超出预算的刷新推迟到下个间隔。
 */
internal object SpeakerSpeculationPolicy {
    /** 单次刷新的嵌入耗时预算（毫秒）。 */
    const val BUDGET_MS: Double = 400.0

    /** 刷新间隔下限（毫秒新语音）。 */
    const val MIN_INTERVAL_MS: Double = 2000.0

    /** 刷新间隔上限（毫秒新语音）。 */
    const val MAX_INTERVAL_MS: Double = 4000.0

    /** 未测得耗时前的单窗成本估计：winSec 2.5 × 实测 47ms/s。 */
    const val DEFAULT_PER_WINDOW_MS: Double = 117.0

    fun defaultIntervalSamples(sampleRate: Int, hopSamples: Int): Long =
        intervalSamples(sampleRate, hopSamples, 0.0, DEFAULT_PER_WINDOW_MS)

    /**
     * 自适应间隔：至少 [MIN_INTERVAL_MS] 且至少两倍上次刷新耗时；不超过 [MAX_INTERVAL_MS]，
     * 也不超过预算能承受的窗数对应的间隔（单窗很慢的设备自动降频到每轮一窗以内）。
     */
    fun intervalSamples(sampleRate: Int, hopSamples: Int, lastRefreshCostMs: Double,
        perWindowMs: Double): Long {
        if (sampleRate <= 0 || hopSamples <= 0) return Long.MAX_VALUE
        val backoffMs = max(MIN_INTERVAL_MS, lastRefreshCostMs * 2.0)
        val perWindow = if (perWindowMs > 0.0) perWindowMs else DEFAULT_PER_WINDOW_MS
        val budgetWindows = max(1.0, (BUDGET_MS / perWindow).roundToLong().toDouble())
        val budgetMs = min(MAX_INTERVAL_MS, budgetWindows * hopMs(hopSamples, sampleRate))
        val intervalMs = min(max(backoffMs, MIN_INTERVAL_MS), max(MIN_INTERVAL_MS, budgetMs))
        return (intervalMs * sampleRate / 1000.0).roundToLong().coerceAtLeast(hopSamples.toLong())
    }

    /**
     * 单批刷新最多现算的窗数：每窗耗时 × 窗数 ≤ [BUDGET_MS]，至少 1 窗。
     * 预算只限制单批规模（后台任务占锁时长），不阻止预热推进：剩余窗由后续提交
     * 继续补算，端点未命中窗按原路径现算兜底。
     */
    fun maxWindowsPerTask(perWindowMs: Double): Int {
        val perWindow = if (perWindowMs > 0.0) perWindowMs else DEFAULT_PER_WINDOW_MS
        return max(1, (BUDGET_MS / perWindow).roundToLong().toInt())
    }

    /** 语音结束后的静音期按"每可新算一窗就提交"保持缓存完整（hop 到齐即提交）。 */
    fun shouldKeepUp(samplesSinceLastSubmit: Long, hopSamples: Long): Boolean =
        hopSamples > 0 && samplesSinceLastSubmit >= hopSamples

    private fun hopMs(hopSamples: Int, sampleRate: Int): Double =
        hopSamples * 1000.0 / sampleRate.coerceAtLeast(1)
}
