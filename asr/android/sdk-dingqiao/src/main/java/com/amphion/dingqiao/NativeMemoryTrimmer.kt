package com.amphion.dingqiao

/**
 * 进程级原生堆物理页归还工具：释放 ORT/sherpa/FST 对象后，Android scudo / jemalloc
 * 分配器默认保留自由页，需显式 `mallopt(M_PURGE, 0)` 将空页交还内核以压降 PSS。
 */
internal object NativeMemoryTrimmer {

    private val libraryLoaded: Boolean by lazy {
        runCatching {
            System.loadLibrary("amphion_diarization_jni")
            true
        }.getOrDefault(false)
    }

    @JvmStatic
    private external fun nativePurgeHeap(): Boolean

    fun purge(): Boolean =
        if (libraryLoaded) runCatching { nativePurgeHeap() }.getOrDefault(false) else false
}
