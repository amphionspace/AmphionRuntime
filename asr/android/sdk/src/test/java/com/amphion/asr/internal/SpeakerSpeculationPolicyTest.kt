package com.amphion.asr.internal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** 投机刷新调度策略的确定性单测：间隔自适应夹紧、预算门、静音保持节奏。 */
class SpeakerSpeculationPolicyTest {
    @Test
    fun defaultIntervalClampedToTwoSeconds() {
        assertEquals(2_000L * 16_000 / 1_000, SpeakerSpeculationPolicy.defaultIntervalSamples(16_000, 16_000))
    }

    @Test
    fun intervalBacksOffAfterCostlyRefreshButNeverExceedsFourSeconds() {
        // 上次刷新 1.5s：回退 3s，夹在 [2s, 4s] 内。
        val backedOff = SpeakerSpeculationPolicy.intervalSamples(16_000, 16_000, 1_500.0, 117.0)
        assertEquals(3_000L * 16_000 / 1_000, backedOff)
        // 上次刷新 5s：回退 10s 被上限与预算共同压住——预算内只容 3 窗（hop 1s），间隔 3s。
        val capped = SpeakerSpeculationPolicy.intervalSamples(16_000, 16_000, 5_000.0, 117.0)
        assertEquals(3_000L * 16_000 / 1_000, capped)
    }

    @Test
    fun budgetSlowsDownWhenSingleWindowIsExpensive() {
        // 单窗 400ms：预算内只容一窗，间隔不超过一窗的 hop 时长对应值，但仍不低于 2s 下限。
        val slow = SpeakerSpeculationPolicy.intervalSamples(16_000, 16_000, 0.0, 400.0)
        assertEquals(2_000L * 16_000 / 1_000, slow)
        // 单窗成本极高（800ms）：预算一轮一窗都紧张，间隔仍取 2s 下限（预算门负责推迟）。
        val verySlow = SpeakerSpeculationPolicy.intervalSamples(16_000, 16_000, 0.0, 800.0)
        assertEquals(2_000L * 16_000 / 1_000, verySlow)
    }

    @Test
    fun maxWindowsPerTaskCapsBatchCostButNeverStarves() {
        // 单窗 117ms：预算 400ms 内最多 3 窗。
        assertEquals(3, SpeakerSpeculationPolicy.maxWindowsPerTask(117.0))
        // 单窗 400ms：一批一窗。
        assertEquals(1, SpeakerSpeculationPolicy.maxWindowsPerTask(400.0))
        // 单窗极慢（800ms）：仍至少一窗，不饿死预热。
        assertEquals(1, SpeakerSpeculationPolicy.maxWindowsPerTask(800.0))
        // 单窗很快（50ms）：一批 8 窗。
        assertEquals(8, SpeakerSpeculationPolicy.maxWindowsPerTask(50.0))
        // 未测得耗时：按默认单窗成本估计。
        assertEquals(3, SpeakerSpeculationPolicy.maxWindowsPerTask(0.0))
    }

    @Test
    fun keepUpRequiresOneFullHop() {
        assertTrue(SpeakerSpeculationPolicy.shouldKeepUp(16_000, 16_000))
        assertTrue(SpeakerSpeculationPolicy.shouldKeepUp(17_000, 16_000))
        assertFalse(SpeakerSpeculationPolicy.shouldKeepUp(15_999, 16_000))
        assertFalse(SpeakerSpeculationPolicy.shouldKeepUp(16_000, 0))
    }
}
