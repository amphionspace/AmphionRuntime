package com.amphion.asr.internal

import com.amphion.asr.AsrLanguage
import org.junit.Assert.assertEquals
import org.junit.Test

class MetricsCollectorTest {
    private class FakeClock(var now: Long = 1_000L)

    private fun collector(clock: FakeClock) =
        MetricsCollector(sessionId = 1, language = AsrLanguage.ZH_EN, elapsedRealtime = { clock.now })

    @Test
    fun endpointWithoutFinalDoesNotLeakIntoTheNextFinishedUtterance() {
        val clock = FakeClock()
        val metrics = collector(clock)
        metrics.onPcmAccepted(3_200)
        clock.now = 2_000L
        metrics.onEndpointDetected()
        metrics.onRawFinalReady()
        metrics.onEndpointDiscarded()

        clock.now = 9_000L
        metrics.onPcmAccepted(3_200)
        metrics.onRawFinalReady()
        clock.now = 9_300L

        assertEquals(-1L, metrics.snapshotUtterance(0L, null).endpointToFinalLatencyMs)
    }

    @Test
    fun publishedEndpointReportsItsOwnLatency() {
        val clock = FakeClock()
        val metrics = collector(clock)
        metrics.onPcmAccepted(3_200)
        clock.now = 2_000L
        metrics.onEndpointDetected()
        metrics.onEndpointDiscarded()

        clock.now = 5_000L
        metrics.onEndpointDetected()
        metrics.onRawFinalReady()
        clock.now = 5_240L

        assertEquals(240L, metrics.snapshotUtterance(0L, null).endpointToFinalLatencyMs)
    }

    @Test
    fun snapshotClearsTheEndpointForTheNextUtterance() {
        val clock = FakeClock()
        val metrics = collector(clock)
        metrics.onPcmAccepted(3_200)
        metrics.onEndpointDetected()
        clock.now = 1_150L
        assertEquals(150L, metrics.snapshotUtterance(0L, null).endpointToFinalLatencyMs)

        clock.now = 6_000L
        metrics.onPcmAccepted(3_200)
        metrics.onRawFinalReady()
        assertEquals(-1L, metrics.snapshotUtterance(0L, null).endpointToFinalLatencyMs)
    }
}
