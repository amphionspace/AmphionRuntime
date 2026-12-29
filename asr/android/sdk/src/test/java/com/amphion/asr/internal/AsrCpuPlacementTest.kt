package com.amphion.asr.internal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class AsrCpuPlacementTest {
    @get:Rule
    val tmp = TemporaryFolder()

    // BRA-AL00：4×1.53 GHz + 3×2.15 GHz + 1×2.62 GHz。
    private val braAl00 = (0..3).associateWith { 1_530_000L } +
        (4..6).associateWith { 2_150_000L } + mapOf(7 to 2_620_000L)

    @Test
    fun pinsEveryCoreFasterThanTheSlowestCluster() {
        assertEquals(listOf(4, 5, 6, 7), AsrCpuPlacement.performanceCpus(braAl00, numThreads = 2))
        assertEquals(
            ";AmphionCpuIds=4,5,6,7;AmphionAllowSpinning=1",
            AsrCpuPlacement.providerOptions(braAl00, numThreads = 2),
        )
    }

    @Test
    fun uniformCoresKeepTheDefaultPolicy() {
        val uniform = (0..7).associateWith { 2_000_000L }
        assertTrue(AsrCpuPlacement.performanceCpus(uniform, numThreads = 2).isEmpty())
        // 不绑核时也不开自旋：保持 0038 的 Run 后停止自旋。
        assertEquals("", AsrCpuPlacement.providerOptions(uniform, numThreads = 2))
    }

    @Test
    fun tooFewFastCoresForTheThreadsAreNotPinned() {
        val oneBig = (0..6).associateWith { 1_800_000L } + mapOf(7 to 2_800_000L)
        assertTrue(AsrCpuPlacement.performanceCpus(oneBig, numThreads = 2).isEmpty())
        val twoBig = (0..5).associateWith { 1_800_000L } + (6..7).associateWith { 2_800_000L }
        assertEquals(listOf(6, 7), AsrCpuPlacement.performanceCpus(twoBig, numThreads = 2))
        assertTrue(AsrCpuPlacement.performanceCpus(twoBig, numThreads = 4).isEmpty())
    }

    @Test
    fun emptyOrSingleCpuTopologyIsNotPinned() {
        assertTrue(AsrCpuPlacement.performanceCpus(emptyMap(), numThreads = 2).isEmpty())
        assertTrue(AsrCpuPlacement.performanceCpus(mapOf(0 to 2_000_000L), numThreads = 1).isEmpty())
    }

    @Test
    fun readsMaxFrequenciesFromSysfsLayout() {
        val root = tmp.newFolder("cpu")
        braAl00.forEach { (id, khz) -> writeMaxFreq(root, id, "$khz\n") }
        File(root, "cpufreq").mkdirs() // 非 cpuN 目录要忽略
        File(root, "online").writeText("0-7\n")
        assertEquals(braAl00, AsrCpuPlacement.readMaxFrequencies(root))
    }

    @Test
    fun anUnreadableCoreAbandonsDetection() {
        val root = tmp.newFolder("cpu")
        writeMaxFreq(root, 0, "1530000")
        File(root, "cpu1").mkdirs() // 没有 cpufreq：拓扑残缺
        assertTrue(AsrCpuPlacement.readMaxFrequencies(root).isEmpty())
        val garbled = tmp.newFolder("cpu2root")
        writeMaxFreq(garbled, 0, "1530000")
        writeMaxFreq(garbled, 1, "n/a")
        assertTrue(AsrCpuPlacement.readMaxFrequencies(garbled).isEmpty())
    }

    @Test
    fun uniformFrequencyFallsBackToCpuCapacity() {
        val uniformFreqs = (0..7).associateWith { 2_000_000L }
        val ec521sCapacities = (0..5).associateWith { 366L } + (6..7).associateWith { 1024L }
        assertEquals(
            listOf(6, 7),
            AsrCpuPlacement.performanceCpus(uniformFreqs, ec521sCapacities, numThreads = 2),
        )
        assertEquals(
            ";AmphionCpuIds=6,7;AmphionAllowSpinning=1",
            AsrCpuPlacement.providerOptions(uniformFreqs, ec521sCapacities, numThreads = 2),
        )
        assertEquals(
            ";AmphionCpuIds=6,7",
            AsrCpuPlacement.providerOptions(uniformFreqs, ec521sCapacities, numThreads = 2, allowSpinning = false),
        )
        assertTrue(AsrCpuPlacement.shouldShareBigCoresWithVoiceprint(uniformFreqs, ec521sCapacities, numThreads = 2))
        assertEquals(listOf(0, 8, 17, 25), SpeakerVerifier.sampleWindowStarts((0..25).toList(), 4))
        assertEquals(listOf(0, 1, 2), SpeakerVerifier.sampleWindowStarts(listOf(0, 1, 2), 4))
        val root = tmp.newFolder("cpu_cap")
        ec521sCapacities.forEach { (id, cap) ->
            File(root, "cpu$id").apply { mkdirs() }.resolve("cpu_capacity").writeText("$cap\n")
        }
        assertEquals(ec521sCapacities, AsrCpuPlacement.readCpuCapacities(root))
    }

    private fun writeMaxFreq(root: File, id: Int, text: String) {
        File(root, "cpu$id/cpufreq").apply { mkdirs() }.resolve("cpuinfo_max_freq").writeText(text)
    }
}
