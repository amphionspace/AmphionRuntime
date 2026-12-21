package com.amphion.asr.internal

import java.lang.Float.floatToIntBits

/**
 * 按 (缓冲代, 窗起点, 窗长, 校验和) 精确匹配的窗嵌入缓存。
 *
 * 命中前提是窗 PCM 与缓存时逐位一致：缓存键之外再以 FNV-1a 64 校验和复核窗内容，
 * 缓冲被封顶裁剪（UTT_MAX_SAMPLES 25s）或任何内容漂移都会导致未命中并回退现算，
 * 因此缓存命中与同步现算在数学上给出同一 embedding，分数语义零变化。
 */
internal class SpeakerWindowEmbeddingCache {
    private class Entry(
        val epoch: Long,
        val start: Int,
        val length: Int,
        val checksum: Long,
        val embedding: FloatArray,
    )

    private val entries = HashMap<Int, Entry>()

    @Synchronized
    fun put(epoch: Long, start: Int, length: Int, checksum: Long, embedding: FloatArray) {
        entries[start] = Entry(epoch, start, length, checksum, embedding)
    }

    @Synchronized
    fun lookup(epoch: Long, start: Int, length: Int, checksum: Long): FloatArray? {
        val entry = entries[start] ?: return null
        if (entry.epoch != epoch || entry.length != length || entry.checksum != checksum) {
            return null
        }
        return entry.embedding
    }

    @Synchronized
    fun clear() {
        entries.clear()
    }
}

/** FNV-1a 64：对窗样本的 float 位型逐个混合，长度与内容共同决定校验和。 */
internal fun windowChecksum(samples: FloatArray, start: Int, length: Int): Long {
    var hash = -0x340d631b7bdddcdbL // FNV offset basis
    val end = start + length
    var index = start
    while (index < end) {
        hash = hash xor floatToIntBits(samples[index]).toLong()
        hash *= 0x100000001b3L
        index++
    }
    return hash
}
