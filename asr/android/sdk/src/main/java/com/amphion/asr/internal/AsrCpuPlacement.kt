package com.amphion.asr.internal

import java.io.File

/**
 * 流式 ASR 的 CPU 放置：每 640 ms 才解码一块，块间调度器会把解码线程放到降频的小核上，
 * 下一块要先付唤醒和升频的代价（BRA-AL00 实测冷块编码约 113 ms、热块约 73 ms）。
 * 这里按各核最高频率挑出比最慢一簇更快的核，交给 sherpa 补丁 0040 把解码线程绑上去，
 * SessionImpl 再把回调线程与后处理线程也绑上（息屏时只绑解码线程会让下游留在被限频的小核上，
 * BRA-AL00 息屏 finish→last 约 2.2 s；三者都绑约 0.67 s）。绑核后再允许 ORT 空闲自旋，
 * 省掉解码搜索里每次短 Run 的 worker 唤醒。
 *
 * 绑核与自旋同进同退：识别不出快核（所有核同频、频率不可读、快核数少于推理线程数）时
 * 两者都不开，保持补丁 0038 的“Run 结束即停止自旋”（EC521S 上省约 30% CPU）。
 * 只改调度，不改计算：同输入的识别结果逐位不变。
 */
internal object AsrCpuPlacement {
    private const val CPU_ROOT = "/sys/devices/system/cpu"
    private val CPU_DIR = Regex("cpu(\\d+)")

    private val maxFrequenciesKhz: Map<Int, Long> by lazy { readMaxFrequencies(File(CPU_ROOT)) }
    private val cpuCapacities: Map<Int, Long> by lazy { readCpuCapacities(File(CPU_ROOT)) }

    /** 追加到 provider 的内联选项（以 `;` 开头）；不绑核时为空串。 */
    fun providerOptions(numThreads: Int, allowSpinning: Boolean = true): String =
        providerOptions(maxFrequenciesKhz, cpuCapacities, numThreads, allowSpinning)

    internal fun providerOptions(maxFrequenciesKhz: Map<Int, Long>, numThreads: Int): String =
        providerOptions(maxFrequenciesKhz, emptyMap(), numThreads, allowSpinning = true)

    internal fun providerOptions(
        maxFrequenciesKhz: Map<Int, Long>,
        cpuCapacities: Map<Int, Long>,
        numThreads: Int,
        allowSpinning: Boolean = true,
    ): String {
        val cpus = performanceCpus(maxFrequenciesKhz, cpuCapacities, numThreads)
        if (cpus.isEmpty()) return ""
        val spin = if (allowSpinning) ";AmphionAllowSpinning=1" else ""
        return ";AmphionCpuIds=${cpus.joinToString(",")}$spin"
    }

    /** 仅 2 颗大核时若开启声纹，需让出空闲自旋以免饿死 eres2net。 */
    internal fun shouldShareBigCoresWithVoiceprint(
        maxFrequenciesKhz: Map<Int, Long>,
        cpuCapacities: Map<Int, Long>,
        numThreads: Int,
    ): Boolean = shouldShareBigCoresWithVoiceprint(performanceCpus(maxFrequenciesKhz, cpuCapacities, numThreads))

    internal fun shouldShareBigCoresWithVoiceprint(numThreads: Int): Boolean =
        shouldShareBigCoresWithVoiceprint(maxFrequenciesKhz, cpuCapacities, numThreads)

    private fun shouldShareBigCoresWithVoiceprint(cpus: List<Int>): Boolean =
        cpus.isNotEmpty() && cpus.size <= 2

    /** 比最慢一簇更快的核；数量不足以容纳全部推理线程（且至少 2 个）时返回空。 */
    internal fun performanceCpus(maxFrequenciesKhz: Map<Int, Long>, numThreads: Int): List<Int> =
        selectFasterCores(maxFrequenciesKhz, numThreads)

    /**
     * 先按 maxFrequenciesKhz 选快核；若所有核同频或不可读（例如 MT6853 全核上报 2.0 GHz），
     * 回退使用 cpu_capacity 区分大小核（例如 A55=366, A76=1024）。
     */
    internal fun performanceCpus(
        maxFrequenciesKhz: Map<Int, Long>,
        cpuCapacities: Map<Int, Long>,
        numThreads: Int,
    ): List<Int> =
        selectFasterCores(maxFrequenciesKhz, numThreads)
            .ifEmpty { selectFasterCores(cpuCapacities, numThreads) }

    private fun selectFasterCores(metricsByCpu: Map<Int, Long>, numThreads: Int): List<Int> {
        if (metricsByCpu.size < 2) return emptyList()
        val slowest = metricsByCpu.values.minOrNull() ?: return emptyList()
        val faster = metricsByCpu.filterValues { it > slowest }.keys.sorted()
        return if (faster.size >= maxOf(2, numThreads)) faster else emptyList()
    }

    /** cpuN/cpufreq/cpuinfo_max_freq（kHz）；任一核读不到就整体放弃，避免按残缺拓扑绑核。 */
    internal fun readMaxFrequencies(root: File): Map<Int, Long> =
        readCpuMetric(root, "cpufreq/cpuinfo_max_freq")

    /** cpuN/cpu_capacity；任一核读不到就整体放弃。 */
    internal fun readCpuCapacities(root: File): Map<Int, Long> =
        readCpuMetric(root, "cpu_capacity")

    private fun readCpuMetric(root: File, relativePath: String): Map<Int, Long> {
        val cpus = root.listFiles()
            ?.mapNotNull { dir -> CPU_DIR.matchEntire(dir.name)?.groupValues?.get(1)?.toIntOrNull()?.let { it to dir } }
            ?: return emptyMap()
        val out = HashMap<Int, Long>()
        for ((id, dir) in cpus) {
            val value = runCatching {
                File(dir, relativePath).readText().trim().toLong()
            }.getOrNull() ?: return emptyMap()
            if (value <= 0) return emptyMap()
            out[id] = value
        }
        return out
    }
}
