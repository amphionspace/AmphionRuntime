package com.amphion.asr.internal

import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * 按到达顺序给发言段分配说话人身份：声纹嵌入 + 增量质心。
 *
 * 为什么需要它：Sortformer 的四个槽位在"三人依次讲话"这类排列上会把不同的人并成一个
 * （主机实测 10 组只有 4 组正确，真机同口径 10/10 复现），而且是高置信度误并
 * （第 2 人在本该属于它的槽位上最大概率仅 0.030），调阈值、延长发言、全上下文重跑都无效。
 * 声纹嵌入在同一批材料上可分（同人最小 0.535、异人最大 0.338，余量 0.197），所以这里让
 * Sortformer 只管"何时有人说话"，身份改由嵌入决定。
 *
 * 本文件是**纯算术**：不读音频、不碰模型，嵌入由调用方给。与鸿蒙
 * `SpeakerIdentityAssigner.ts` 逐条镜像，常量必须一致。
 * 主机评测与定参见 `asr/tools/speaker/20_eval_campplus_identity_hybrid.py`。
 *
 * 可见性：public 只为了让 sdk-dingqiao 模块的角色分离会话能用（Gradle 模块间没有 internal 互通），
 * 不是对接入方的公开 API；放在 internal 包下，不出现在接口文档。
 */
public data class SpeakerIdentityDecision(
    /** 身份编号，或 [SpeakerIdentityAssigner.UNASSIGNED]。 */
    val identity: Int,
    /** 并入已有身份时为余弦相似度；新开身份时为 0（没有可比先验）。 */
    val confidence: Double,
)

public class SpeakerIdentityAssigner(
    maxSpeakers: Int,
    private val threshold: Double = MERGE_THRESHOLD,
    minAssignSeconds: Double = MIN_ASSIGN_SECONDS,
    private val distinctFloor: Double = DISTINCT_IDENTITY_FLOOR,
    floorMinOverlapRatio: Double = DISTINCT_FLOOR_MIN_OVERLAP_RATIO,
    floorShortSeconds: Double = DISTINCT_FLOOR_SHORT_SECONDS,
    slotContinuationGapSeconds: Double = SLOT_CONTINUATION_GAP_SECONDS,
) {
    private val maximumSpeakers = maxSpeakers.coerceAtLeast(1)
    private val minimumAssignSeconds = max(0.0, minAssignSeconds)
    private val floorMinimumOverlapRatio = floorMinOverlapRatio
    private val floorShortMaximumSeconds = max(0.0, floorShortSeconds)
    private val slotContinuationMaximumGapSeconds = max(0.0, slotContinuationGapSeconds)
    /** 每个身份已分配的段（起, 止, 槽位），单位秒，下标与 [centroids] 对应。 */
    private val ranges = mutableListOf<MutableList<Triple<Double, Double, Int>>>()
    private val centroids = mutableListOf<FloatArray>()
    private val counts = mutableListOf<Int>()

    /**
     * 处理一个发言段。必须按到达顺序调用：质心是增量更新的，顺序影响结果。
     *
     * @param embedding 该段的声纹嵌入；内部会再归一化一次，调用方不必保证。
     * @param durationSeconds 该段时长，短于 [MIN_ASSIGN_SECONDS] 则不赋身份。
     * @param beginSeconds 该段起点（秒），用于算与已有身份的时间重叠，见
     *   [DISTINCT_FLOOR_MIN_OVERLAP_RATIO]。不传时同人并入带只对短段生效。
     * @param endSeconds 该段终点（秒）。
     * @param slot 该段所在的分割模型槽位，用于识别块边界切出来的同人续接段；负数表示未知。
     */
    fun assign(
        embedding: FloatArray,
        durationSeconds: Double,
        beginSeconds: Double = Double.NaN,
        endSeconds: Double = Double.NaN,
        slot: Int = -1,
        allowSlotContinuation: Boolean = true,
    ): SpeakerIdentityDecision {
        if (durationSeconds < minimumAssignSeconds || embedding.isEmpty()) {
            return SpeakerIdentityDecision(UNASSIGNED, 0.0)
        }
        val e = normalized(embedding)
        var best = -1
        var score = -1.0
        for (index in centroids.indices) {
            val similarity = dot(centroids[index], e)
            if (similarity > score) {
                score = similarity
                best = index
            }
        }

        // 同槽位续接优先：块边界把同一个人切成相邻段时，并回持有前一段的那个身份（满员后同样生效，
        // 避免三人声纹模式在 9.92 s 块边界同槽位跳号；若另一人以明显优势 >= 0.15 胜出则不强并）。
        // 经声学停顿切分出的后半段关闭该续接，交由声纹相似度独立判定是否换人。
        val continuation = if (best >= 0 && allowSlotContinuation) {
            slotContinuationIdentity(beginSeconds, slot)
        } else {
            -1
        }
        val continuationScore = if (continuation >= 0) dot(centroids[continuation], e) else -1.0

        val identitySlot: Int
        val confidence: Double
        if (continuation >= 0 && continuationScore >= distinctFloor &&
            (best < 0 || score - continuationScore < SLOT_CONTINUATION_MAX_MARGIN)
        ) {
            identitySlot = continuation
            confidence = continuationScore
        } else if (best >= 0 && score >= threshold) {
            identitySlot = best
            confidence = score
        } else if (best >= 0 && score >= distinctFloor && centroids.size < maximumSpeakers &&
            (durationSeconds <= floorShortMaximumSeconds ||
                overlapSeconds(best, beginSeconds, endSeconds) >=
                floorMinimumOverlapRatio * durationSeconds)
        ) {
            // 同一个人被拆成多轨时，两条轨道同时活跃，其嵌入又常落在 [distinctFloor, threshold)
            // 这条带里（按 0.50 判会给他连开 2~3 个身份，单人听写于是没有"角色1"）；真换人是
            // 接话、几乎不重叠，必须自己过 threshold 才算同一人。
            identitySlot = best
            confidence = score
        } else if (centroids.size < maximumSpeakers) {
            centroids += e.copyOf()
            counts += 0
            ranges += mutableListOf<Triple<Double, Double, Int>>()
            identitySlot = centroids.size - 1
            confidence = 0.0                 // 新开身份没有可比的先验
        } else {
            identitySlot = best              // 满员且都不够像，只能并入最近的
            confidence = max(0.0, score)
        }

        // 质心 = 历史均值与本段的归一化合成；count 从 0 起，所以首次更新后质心就是该段嵌入
        val centroid = centroids[identitySlot]
        val merged = FloatArray(centroid.size)
        for (index in centroid.indices) {
            merged[index] = centroid[index] * counts[identitySlot] +
                (if (index < e.size) e[index] else 0f)
        }
        counts[identitySlot] = counts[identitySlot] + 1
        centroids[identitySlot] = normalized(merged)
        if (endSeconds > beginSeconds) {
            val list = ranges[identitySlot]
            list += Triple(beginSeconds, endSeconds, slot)
            if (list.size > RANGE_HISTORY) list.removeAt(0)
        }
        return SpeakerIdentityDecision(identitySlot, confidence)
    }

    /**
     * 持有"与本段同槽位、首尾相接"那一段的身份；没有则返回 -1。
     * 见 [SLOT_CONTINUATION_GAP_SECONDS]。
     */
    private fun slotContinuationIdentity(beginSeconds: Double, slot: Int): Int {
        if (slot < 0 || !(beginSeconds >= 0)) return -1
        for (index in ranges.indices) {
            for ((_, end, trackSlot) in ranges[index]) {
                if (trackSlot == slot &&
                    kotlin.math.abs(beginSeconds - end) <= slotContinuationMaximumGapSeconds
                ) {
                    return index
                }
            }
        }
        return -1
    }

    /** 本段与某身份已分配时间段的重叠秒数。没有时间信息时返回 0。 */
    private fun overlapSeconds(identity: Int, beginSeconds: Double, endSeconds: Double): Double {
        if (identity < 0 || identity >= ranges.size) return 0.0
        if (!(endSeconds > beginSeconds)) return 0.0
        var total = 0.0
        for ((begin, end, _) in ranges[identity]) {
            val overlap = minOf(endSeconds, end) - maxOf(beginSeconds, begin)
            if (overlap > 0) total += overlap
        }
        return total
    }

    /** 已开出的身份数。 */
    fun identityCount(): Int = centroids.size

    /**
     * 清空。**不要**按 120 s 公共提交周期调用：质心必须在整个会话内保留，否则身份每个周期
     * 重新编号，那本身就是"角色错乱"的一种形态。只在会话结束时清。
     */
    fun reset() {
        centroids.clear()
        counts.clear()
        ranges.clear()
    }

    private fun dot(a: FloatArray, b: FloatArray): Double {
        var sum = 0.0
        val n = minOf(a.size, b.size)
        for (index in 0 until n) sum += a[index].toDouble() * b[index]
        return sum
    }

    private fun normalized(v: FloatArray): FloatArray {
        var sum = 0.0
        for (value in v) sum += value.toDouble() * value
        val norm = sqrt(sum)
        if (norm <= 0.0) return v.copyOf()
        val out = FloatArray(v.size)
        for (index in v.indices) out[index] = (v[index] / norm).toFloat()
        return out
    }

    public companion object {
        /**
         * 并入已有身份所需的最小余弦相似度。与鸿蒙 `IDENTITY_MERGE_THRESHOLD` 一致。
         *
         * 定参依据见鸿蒙侧同名常量的注释：客户现网 4 条在 0.35~0.50 均为 34/34，
         * 25 位真实会议说话人上 0.50 的合计错误率 0.346%（0.45 为 1.211%，且误并占 3.7 倍）。
         */
        const val MERGE_THRESHOLD = 0.50

        /**
         * 允许开新身份的上限：与最相近身份的余弦低于此值才认为确实换人。
         * 落在 [DISTINCT_IDENTITY_FLOOR, MERGE_THRESHOLD) 的段并入最相近身份，
         * 避免同一说话人被拆成多个身份（缺陷 #77：单人听写没有"角色1"）。
         */
        const val DISTINCT_IDENTITY_FLOOR = 0.40

        /**
         * 同人并入带要求的时间重叠占比：本段与最相近身份已分配轨道的重叠，占本段时长的比例。
         * 定参依据见鸿蒙侧同名常量 `IDENTITY_DISTINCT_FLOOR_MIN_OVERLAP_RATIO` 的注释——
         * 同一个人被分割模型拆进多个槽位时两条轨道同时活跃（#77 实测重叠 100%），真换人是
         * 接话（自造走访两人实测重叠 16%），分数与时长都分不开这两种情形。
         */
        const val DISTINCT_FLOOR_MIN_OVERLAP_RATIO = 0.5

        /**
         * 短于这个时长的段免除重叠要求，仍走并入带：这么短的段嵌入本就不可靠。
         * 取 1.0 的依据见鸿蒙侧同名常量注释（放到 2.0 时最短发言时长扫描在 1.5/1.8 s 两档
         * 会把第三个人并掉，曲线非单调）。
         */
        const val DISTINCT_FLOOR_SHORT_SECONDS = 1.0

        /**
         * 同槽位续接允许的最大间隔（秒）。定参依据见鸿蒙侧同名常量
         * `IDENTITY_SLOT_CONTINUATION_GAP_SECONDS`：Sortformer 轨道按 9.92 s 块切开，一个人
         * 连续说话会被切成同槽位、首尾相接、互不重叠的相邻段（客户 #36 会议录音实测对前一段
         * 只打 0.407、重叠 0），光靠重叠条件会给它多开一个角色。
         */
        const val SLOT_CONTINUATION_GAP_SECONDS = 0.2
        private const val SLOT_CONTINUATION_MAX_MARGIN = 0.15

        /** 每个身份最多记这么多条已分配时间段，用于算重叠。 */
        private const val RANGE_HISTORY = 16

        /**
         * 短于这个时长的发言段不赋身份、也不更新质心。
         *
         * 实测 1.0 s 门槛要牺牲 13% 的发言段换**零**准确率收益，故取 0.5 s（损 2%）。
         * 评测数据的参考段最短 1.27 s，测不出门槛本来要防的短段危害，所以保留一个低门槛
         * 而非去掉。
         */
        const val MIN_ASSIGN_SECONDS = 0.5

        /** 未赋身份。与公开 `speakerIndex` 的"不确定"取值一致。 */
        const val UNASSIGNED = -1
    }
}
