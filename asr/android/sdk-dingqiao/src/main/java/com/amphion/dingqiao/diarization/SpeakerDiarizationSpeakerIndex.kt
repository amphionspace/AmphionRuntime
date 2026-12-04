package com.amphion.dingqiao.diarization

internal fun speakerIndexFromInternalId(speakerId: String, maxSpeakers: Int): Int {
    if (!speakerId.startsWith("S")) return -1
    val oneBased = speakerId.substring(1).toIntOrNull() ?: return -1
    return if (oneBased in 1..maxSpeakers) oneBased - 1 else -1
}

/**
 * 与鸿蒙 `speakerIndexesFromInternalIds(ids, maxSpeakers, preserveUnassigned)` 同义：已知角色去重按出现顺序，
 * `preserveUnassigned=true` 时未归属/超出上限的身份保留一个 `-1`（"这句还观察到一位未识别的声音"），
 * 而不是悄悄丢掉。此前安卓把第三个参数当 `excludeUnknown` 用，同样传 `true` 却把 -1 全部过滤，
 * 两端对同一句给出不同的 `secondarySpeakerIndexes`。
 */
internal fun speakerIndexesFromInternalIds(
    speakerIds: List<String>,
    maxSpeakers: Int,
    preserveUnassigned: Boolean,
): List<Int> {
    val indexes = mutableListOf<Int>()
    for (speakerId in speakerIds) {
        val value = speakerIndexFromInternalId(speakerId, maxSpeakers)
        if (value >= 0 && value !in indexes) indexes += value
        else if (value < 0 && preserveUnassigned && -1 !in indexes) indexes += -1
    }
    return indexes
}
