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

    /** 追加到 provider 的内联选项（以 `;` 开头）；不绑核时为空串。 */
    fun providerOptions(numThreads: Int): String = providerOptions(maxFrequenciesKhz, numThreads)

    internal fun providerOptions(maxFrequenciesKhz: Map<Int, Long>, numThreads: Int): String {
        val cpus = performanceCpus(maxFrequenciesKhz, numThreads)
        return if (cpus.isEmpty()) "" else ";AmphionCpuIds=${cpus.joinToString(",")};AmphionAllowSpinning=1"
    }

    /** 比最慢一簇更快的核；数量不足以容纳全部推理线程（且至少 2 个）时返回空。 */
    internal fun performanceCpus(maxFrequenciesKhz: Map<Int, Long>, numThreads: Int): List<Int> {
        if (maxFrequenciesKhz.size < 2) return emptyList()
        val slowest = maxFrequenciesKhz.values.minOrNull() ?: return emptyList()
        val faster = maxFrequenciesKhz.filterValues { it > slowest }.keys.sorted()
        return if (faster.size >= maxOf(2, numThreads)) faster else emptyList()
    }

    /** cpuN/cpufreq/cpuinfo_max_freq（kHz）；任一核读不到就整体放弃，避免按残缺拓扑绑核。 */
    internal fun readMaxFrequencies(root: File): Map<Int, Long> {
        val cpus = root.listFiles()
            ?.mapNotNull { dir -> CPU_DIR.matchEntire(dir.name)?.groupValues?.get(1)?.toIntOrNull()?.let { it to dir } }
            ?: return emptyMap()
        val out = HashMap<Int, Long>()
        for ((id, dir) in cpus) {
            val khz = runCatching {
                File(dir, "cpufreq/cpuinfo_max_freq").readText().trim().toLong()
            }.getOrNull() ?: return emptyMap()
            if (khz <= 0) return emptyMap()
            out[id] = khz
        }
        return out
    }
}
