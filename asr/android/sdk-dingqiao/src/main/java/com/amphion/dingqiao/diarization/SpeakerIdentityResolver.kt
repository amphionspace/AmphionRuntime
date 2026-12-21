package com.amphion.dingqiao.diarization

import com.amphion.asr.internal.SpeakerIdentityAssigner
import kotlin.math.min

/** 给一段 16 kHz 单声道音频算声纹嵌入；算不出时返回 null。 */
internal typealias SpeakerEmbedFn = (samples: FloatArray) -> FloatArray?

/**
 * 轨道区间 [beginMs, endMs] 内有没有独立于分割模型的语音证据。调用方用 ASR token 时间戳实现。
 *
 * 为什么需要它（客户 #29）：Sortformer 会把录音开头的按键声/环境声报成一段 1.3 s 的"发言"
 * （鸿蒙 Mate 80 真机：0–1330 ms，期间 VAD 无语音、ASR 无 token），它第一个到达，就领走了身份 0，
 * 三位真实说话人于是成了「角色2 / 角色3 / 角色4」。身份号是公开冻结的，必须在开号之前把关。
 * 与鸿蒙 `SpeakerIdentityResolver.ets` 同一套规则。
 */
internal typealias SpeechEvidenceFn = (beginMs: Long, endMs: Long) -> Boolean

/**
 * 把 Sortformer 的发言段换成声纹身份：取回该段音频 -> 算嵌入 -> 增量分配。
 * 与鸿蒙 `SpeakerIdentityResolver.ets` 同一套规则与常量。
 *
 * 嵌入函数是**注入**的，不在这里加载模型：既让本文件能在没有声纹模型的环境下完整单测，
 * 也让调用方决定 extractor 的生命周期（引擎级共享，模型只加载一次）。
 *
 * 时序约束：嵌入必须在**会话期间**逐段算完（块提交回调里），提交与收尾路径只做分配器那几
 * 微秒的算术——收尾路径余量很小，把嵌入堆在 finish 会顶破它。
 */
internal class SpeakerIdentityResolver(
    sampleRate: Int,
    maxSpeakers: Int,
    private val embed: SpeakerEmbedFn,
    retainSeconds: Double = DiarizationPcmWindow.RETAIN_SECONDS,
) {
    private val window = DiarizationPcmWindow(sampleRate, retainSeconds)
    private val assigner = SpeakerIdentityAssigner(maxSpeakers)
    /** 取不到音频的段数，用于诊断：持续非零说明保留窗太短或轨道报得太晚。 */
    var audioMissCount: Int = 0
        private set
    /** 嵌入失败的段数。 */
    var embedFailureCount: Int = 0
        private set
    /** 已算出嵌入、等语音证据的轨道（按到达顺序）。 */
    private val pending = mutableListOf<Pair<SortformerTrack, FloatArray>>()
    /** 因没有语音证据而推迟分配的段数（诊断）。 */
    var deferredCount: Int = 0
        private set
    /** 仍在等语音证据的段数。 */
    val pendingCount: Int get() = pending.size

    /** 分流一份近期 PCM。必须与喂给推理客户端的是同一批字节、同一顺序。 */
    fun appendAudio(pcm: ByteArray) = window.append(pcm)

    /**
     * 对长轨道按声学静音停顿切分，以拆开 Sortformer 误并入同槽位的多人连续说话。
     * 仅切在满足双方最短时长（>= 1 s）的静音中点，不挖空时间轴；切出的后续子段关闭块边界同槽位续接。
     */
    fun splitTracksOnPauses(
        tracks: List<SortformerTrack>,
        asrBoundaryTimesMs: List<Int> = emptyList(),
    ): List<SortformerTrack> {
        if (tracks.isEmpty()) return tracks
        val result = ArrayList<SortformerTrack>(tracks.size)
        for (track in tracks) {
            if (track.endTime - track.beginTime < MIN_PAUSE_SPLIT_TRACK_MS) {
                result += track
                continue
            }
            val samples = window.slice(track.beginTime, track.endTime)
            if (samples == null) {
                result += track
                continue
            }
            val splitPoints = findPauseSplitPoints(track.beginTime, track.endTime, samples, asrBoundaryTimesMs)
            if (splitPoints.isEmpty()) {
                result += track
                continue
            }
            var curBegin = track.beginTime
            var first = true
            for (cutMs in splitPoints) {
                result += SortformerTrack(
                    curBegin,
                    cutMs,
                    track.slot,
                    track.identity,
                    allowSlotContinuation = if (first) track.allowSlotContinuation else false,
                )
                curBegin = cutMs
                first = false
            }
            result += SortformerTrack(curBegin, track.endTime, track.slot, track.identity, allowSlotContinuation = false)
        }
        return result
    }

    private fun findPauseSplitPoints(
        beginTimeMs: Long,
        endTimeMs: Long,
        samples: FloatArray,
        asrBoundaryTimesMs: List<Int>,
    ): List<Long> {
        val stepSamples = FRAME_STEP_MS * sampleRatePerMs
        val winSamples = FRAME_WIN_MS * sampleRatePerMs
        if (samples.size < winSamples) return emptyList()
        val frameDbs = ArrayList<Double>((samples.size - winSamples) / stepSamples + 1)
        var pos = 0
        while (pos + winSamples <= samples.size) {
            var sumSq = 0.0
            for (i in pos until pos + winSamples) {
                val v = samples[i].toDouble()
                sumSq += v * v
            }
            val meanSq = sumSq / winSamples
            frameDbs += 10.0 * kotlin.math.log10(maxOf(meanSq, 1e-12))
            pos += stepSamples
        }
        if (frameDbs.isEmpty()) return emptyList()
        val sortedDbs = frameDbs.sorted()
        val p75 = sortedDbs[(sortedDbs.size * 3) / 4]
        val silThresh = minOf(SILENCE_MAX_DB, p75 - SILENCE_REL_DB)

        val silRuns = mutableListOf<Triple<Long, Long, Int>>()
        var runStart = -1
        for (i in frameDbs.indices) {
            if (frameDbs[i] <= silThresh) {
                if (runStart < 0) runStart = i
            } else if (runStart >= 0) {
                val count = i - runStart
                if (count >= ASR_GUIDED_MIN_SILENCE_FRAMES) {
                    val sb = beginTimeMs + runStart.toLong() * FRAME_STEP_MS
                    val se = beginTimeMs + (i - 1).toLong() * FRAME_STEP_MS + FRAME_WIN_MS
                    silRuns += Triple(sb, se, count)
                }
                runStart = -1
            }
        }
        if (runStart >= 0) {
            val count = frameDbs.size - runStart
            if (count >= ASR_GUIDED_MIN_SILENCE_FRAMES) {
                val sb = beginTimeMs + runStart.toLong() * FRAME_STEP_MS
                val se = beginTimeMs + (frameDbs.size - 1).toLong() * FRAME_STEP_MS + FRAME_WIN_MS
                silRuns += Triple(sb, se, count)
            }
        }
        if (silRuns.isEmpty()) return emptyList()

        val cuts = mutableListOf<Long>()
        var curBegin = beginTimeMs
        for ((sb, se, count) in silRuns) {
            val cut = (se / 10L) * 10L
            val hasAsrGuide = asrBoundaryTimesMs.any { t -> cut >= t - 700L && cut <= t + 200L }
            val requiredFrames = if (hasAsrGuide) ASR_GUIDED_MIN_SILENCE_FRAMES else MIN_SILENCE_FRAMES
            if (count < requiredFrames) continue
            if (sb - curBegin >= MIN_PAUSE_SUBTRACK_MS && endTimeMs - se >= MIN_PAUSE_SUBTRACK_MS &&
                cut > curBegin && cut < endTimeMs
            ) {
                cuts += cut
                curBegin = cut
            }
        }
        return cuts
    }

    private val sampleRatePerMs: Int = 16

    /**
     * 给一批 final 轨道定身份，返回与入参**同序**的身份数组。
     *
     * 轨道内部按起始时间排序后再分配：分配器是增量的，顺序会影响编号，而 Sortformer 是按
     * 槽位报 runs 的（槽位 0 的全部、再槽位 1 的……），不排序会把到达顺序弄乱。
     *
     * 取不到音频或嵌入失败的段返回 [UNRESOLVED]，不猜。
     */
    fun resolve(tracks: List<SortformerTrack>, hasSpeechEvidence: SpeechEvidenceFn? = null): IntArray {
        val identities = IntArray(tracks.size) { UNRESOLVED }
        for (index in tracks.indices.sortedBy { tracks[it].beginTime }) {
            val track = tracks[index]
            // 只取 EMBED_MAX_SECONDS 秒：嵌入几秒即饱和，截断同时降内存与原生算力。
            // 取**中间**而不是开头：Sortformer 报的 run 起点常早于实际语音，从开头切会取到静音，
            // 嵌入与同人其它段相似度趋近 0，于是把一个人拆成多个身份（缺陷 #77）。
            val durationMs = (track.endTime - track.beginTime).coerceAtLeast(0L)
            val embedMs = min(durationMs, EMBED_MAX_SECONDS * 1000L)
            val begin = track.beginTime + (durationMs - embedMs) / 2
            val samples = window.slice(begin, begin + embedMs)
            if (samples == null) {
                audioMissCount += 1
                continue
            }
            val embedding = embed(samples)
            if (embedding == null || embedding.isEmpty()) {
                embedFailureCount += 1
                continue
            }
            // 没有语音证据的段不进分配器：既不开新身份，也不更新质心。嵌入已算好，证据
            // （ASR final）到了由 retryPending 补分配；始终没有证据的段保持 -1，落到 UNKNOWN。
            if (hasSpeechEvidence != null && !hasSpeechEvidence(track.beginTime, track.endTime)) {
                pending += track to embedding
                deferredCount += 1
                continue
            }
            identities[index] = assigner.assign(
                embedding,
                (track.endTime - track.beginTime) / 1000.0,
                track.beginTime / 1000.0,
                track.endTime / 1000.0,
                track.slot,
                track.allowSlotContinuation,
            ).identity
        }
        return identities
    }

    /**
     * 给已有语音证据的待定轨道补分配，身份直接写回 [SortformerTrack.identity]。
     * 按到达顺序处理，返回本次分配的段数。调用时机：每个 ASR final 到达后、下一批轨道分配前。
     */
    fun retryPending(hasSpeechEvidence: SpeechEvidenceFn): Int {
        if (pending.isEmpty()) return 0
        var assigned = 0
        val iterator = pending.iterator()
        while (iterator.hasNext()) {
            val (track, embedding) = iterator.next()
            if (!hasSpeechEvidence(track.beginTime, track.endTime)) continue
            track.identity = assigner.assign(
                embedding,
                (track.endTime - track.beginTime) / 1000.0,
                track.beginTime / 1000.0,
                track.endTime / 1000.0,
                track.slot,
                track.allowSlotContinuation,
            ).identity
            iterator.remove()
            assigned += 1
        }
        return assigned
    }

    /** 已开出的身份数。 */
    fun identityCount(): Int = assigner.identityCount()

    /** 会话结束时清空。**不要**按 120 s 公共提交周期调用，否则身份每周期重新编号。 */
    fun reset() {
        window.reset()
        assigner.reset()
        audioMissCount = 0
        embedFailureCount = 0
        pending.clear()
        deferredCount = 0
    }

    companion object {
        /** 未赋身份。与公开 speakerIndex 的"不确定"取值一致。 */
        const val UNRESOLVED = -1

        /**
         * 每段最多送多少秒音频去算嵌入。
         *
         * 声纹嵌入几秒就饱和，不需要整段。鸿蒙实测（丁桥 4 条、143 个发言段）：不截断 34/34
         * 判对、送入 506 s 音频；截到 3 s 仍是 34/34，送入降到 327 s、嵌入耗时降约 37%；
         * 截到 1 s 才掉到 32/34。取 3 s 是在"2 s 仍满分"之上留一档余量，也压掉了每段切出
         * 整段音频带来的内存尖峰。
         */
        const val EMBED_MAX_SECONDS = 3
        private const val MIN_PAUSE_SPLIT_TRACK_MS = 2_200L
        private const val MIN_PAUSE_SUBTRACK_MS = 1_000L
        private const val FRAME_STEP_MS = 20
        private const val FRAME_WIN_MS = 50
        private const val SILENCE_MAX_DB = -40.0
        private const val SILENCE_REL_DB = 16.0
        private const val MIN_SILENCE_FRAMES = 12
        private const val ASR_GUIDED_MIN_SILENCE_FRAMES = 7
    }
}
