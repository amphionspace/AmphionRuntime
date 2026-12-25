package com.amphion.dingqiao.diarization

import com.amphion.asr.AsrTextNormalization
import kotlin.math.max
import kotlin.math.min

// Measured streaming ASR token emission lag; not an identity threshold.
// See delivery/harmony-dingqiao/docs/UNKNOWN_SPEAKER_BACKFILL.md.
private const val MAX_TOKEN_EMISSION_LAG_MS = 600

// 换人交接段（Sortformer 在换人处给出的短暂双槽激活）在单元首末 token 之间的最大占比；
// 超过即视为真实重叠，不按主说话人归属。与鸿蒙 HANDOFF_MAX_OVERLAP_SHARE 相同。
private const val HANDOFF_MAX_OVERLAP_SHARE = 0.3

// 交接段的绝对容许时长：自录三段对话里 Sortformer 的换人交接段 0.4~0.9 s，1~2 s 的短句碰上一整段
// 交接，占比必然超过 HANDOFF_MAX_OVERLAP_SHARE；不超过这个时长时仍按交接归属（2026-12-18 用户决定，
// 代价是真实短插话更可能归给主说话人，重叠标记与次说话人照常发布）。与鸿蒙 HANDOFF_MAX_OVERLAP_MS 相同。
private const val HANDOFF_MAX_OVERLAP_MS = 1_000

// 换人交接尾部的帧级抖动容限：Sortformer 在换人处可能出现 10~190 ms 的"重叠 → 本人单独 → 重叠/别人"
// 颤振；仅当重叠之后本人继续单独说话超过该时长才视为别人中途插话的真实重叠。与鸿蒙 HANDOFF_TAIL_SOLO_FLICKER_MS 相同。
private const val HANDOFF_TAIL_SOLO_FLICKER_MS = 200

// 句内换人切点两侧各自至少要有的 token 数。单字一侧多是边界抖动而不是换人：字时间戳滞后，P 的句末字落进
// Q 的轨道（"全勤保住|了""登记过|啊"）；Sortformer 起点滞后，Q 的首字留在 P 的轨道（"那|你在外面稍等"）。
// 与鸿蒙 MIN_SPEAKER_CHANGE_SIDE_TOKENS 相同。
private const val MIN_SPEAKER_CHANGE_SIDE_TOKENS = 2

// 同槽位短 UNKNOWN 碎片的最大时长（毫秒）：与 SpeakerIdentityAssigner.MIN_ASSIGN_SECONDS (0.5 s) 对齐。
private const val SHORT_SAME_SLOT_UNKNOWN_MS = 500
private val TRAILING_PUNCT_REGEX = Regex("[\\s，。？！、,.?!；;：:“”\"'（）()]")

internal data class SpeakerTimelineTurn(
    val beginTime: Int,
    val endTime: Int,
    var speakerId: String,
    var secondarySpeakerIds: List<String>,
    var confidence: Float = 0f,
    val overlap: Boolean = false,
    val evidenceKey: String? = null,
    val secondaryEvidenceKeys: List<String> = emptyList(),
    // Keep one ID per acoustic channel, independently of deduplicated display IDs.
    var secondaryEvidenceSpeakerIds: List<String> = secondarySpeakerIds,
    /** 只按 Sortformer 槽位得到的主身份；开启声纹身份后 speakerId 被覆盖，这里保留模型判断。 */
    val modelSpeakerId: String? = null,
)

internal data class DiarizationTranscriptUpdate(
    val utteranceId: String,
    val revision: Int,
    val speakerId: String,
    val secondarySpeakerIds: List<String>,
    val beginTime: Int,
    val endTime: Int,
    val confidence: Float,
)

internal data class DiarizedTranscriptUtterance(
    val utteranceId: String,
    val rawText: String,
    val text: String,
    val beginTime: Int,
    val endTime: Int,
    val speakerId: String,
    val secondarySpeakerIds: List<String>,
    val confidence: Float,
    val overlap: Boolean,
    val sourceUtteranceId: String = utteranceId,
    val speakerInferred: Boolean = false,
    /** 被聚合进本项的全部原 ASR final（按时间）；句子单元上等于 [sourceUtteranceId] 自身。 */
    val sourceUtteranceIds: List<String> = listOf(sourceUtteranceId),
)

/** 句内标点：定稿文本在这些标点后切成显示单元，逐单元归属（与鸿蒙 punctuationUnits 同一正则）。 */
private val PUNCTUATION_CUT = Regex("[，。！？；]\\s*$")

private data class StoredUtterance(
    val audioEndTime: Int,
    val utteranceId: String,
    val rawText: String,
    val text: String,
    val tokens: List<String>,
    val tokenTimesMs: List<Int>,
    val beginTime: Int,
    val endTime: Int,
    var revision: Int,
    var speakerId: String,
    var secondarySpeakerIds: List<String>,
    /** ITN 来源范围（来源偏移指向 [rawText]）；定稿文本对不回 token 时用它对齐，与鸿蒙同义。 */
    val textNormalization: AsrTextNormalization? = null,
)

/** 原文偏移与定稿文本偏移的成对边界（鸿蒙 TranscriptPresentationAlignment）；首尾分别是 0 与全长。 */
private data class TextAlignment(val sourceOffsets: List<Int>, val textOffsets: List<Int>)

internal class DiarizationTranscriptState {
    private val utterances = mutableListOf<StoredUtterance>()
    private var nextUtteranceId = 1
    private val turns = mutableListOf<SpeakerTimelineTurn>()
    // Audio after this point was never inferred (finish-timeout salvage). Its lack of
    // turns is not evidence of silence, so UNKNOWN text there is not backfilled.
    private var evidenceEndTime = Int.MAX_VALUE

    fun limitEvidence(endTime: Int) { evidenceEndTime = minOf(evidenceEndTime, endTime) }

    fun addUtterance(
        rawText: String,
        text: String,
        tokens: List<String>,
        tokenTimesMs: List<Int>,
        beginTime: Int,
        endTime: Int,
        audioEndTime: Int = endTime,
        textNormalization: AsrTextNormalization? = null,
    ): String {
        val id = "u${nextUtteranceId++}"
        val decoded = decodedTranscriptTokens(rawText, tokens, tokenTimesMs)
        val assignment = assignmentFor(beginTime, endTime)
        utterances += StoredUtterance(
            audioEndTime, id, rawText, text, decoded?.first ?: tokens.toList(),
            decoded?.second ?: tokenTimesMs.toList(), beginTime, endTime,
            0, assignment.speakerId, assignment.secondarySpeakerIds, textNormalization,
        )
        return id
    }

    fun currentAssignment(utteranceId: String): DiarizationTranscriptUpdate? {
        val utterance = utterances.find { it.utteranceId == utteranceId } ?: return null
        val assignment = assignmentFor(utterance.beginTime, utterance.endTime)
        return updateFor(utterance, assignment.confidence)
    }

    fun applySpeakerTurns(newTurns: List<SpeakerTimelineTurn>, replace: Boolean = false): List<DiarizationTranscriptUpdate> {
        if (replace) turns.clear()
        if (newTurns.isEmpty()) return refreshUtterances { true }
        turns += newTurns.map { it.copy(
            secondarySpeakerIds = it.secondaryEvidenceSpeakerIds.filter { id -> id != it.speakerId }.distinct(),
            secondaryEvidenceKeys = it.secondaryEvidenceKeys.toList(),
            secondaryEvidenceSpeakerIds = it.secondaryEvidenceSpeakerIds.toList()) }
        return refreshUtterances { utterance ->
            newTurns.any { overlapMs(utterance.beginTime, utterance.endTime, it.beginTime, it.endTime) > 0 }
        }
    }

    fun resolveUnknownSpan(evidenceKey: String, beginTime: Int, endTime: Int, speakerId: String,
        confidence: Float, remap: Map<String, String>) {
        if (endTime <= beginTime) return
        val revised = turns.flatMap { turn ->
            if (turn.evidenceKey != evidenceKey || (remap[evidenceKey] ?: turn.speakerId) != "UNKNOWN" ||
                turn.overlap || turn.secondaryEvidenceSpeakerIds.isNotEmpty() ||
                overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) <= 0) listOf(turn)
            else {
                val start = maxOf(beginTime, turn.beginTime)
                val end = minOf(endTime, turn.endTime)
                buildList {
                    if (turn.beginTime < start) add(turn.copy(endTime = start))
                    add(turn.copy(beginTime = start, endTime = end, speakerId = speakerId, confidence = confidence, evidenceKey = null))
                    if (end < turn.endTime) add(turn.copy(beginTime = end))
                }
            }
        }
        turns.clear()
        turns.addAll(revised)
    }

    // Only called for evidence available before this unpublished window commits.
    fun refineSingleSpeakerSpan(beginTime: Int, cutTime: Int, endTime: Int,
        leftId: String, rightId: String, leftConfidence: Float, rightConfidence: Float,
        remap: Map<String, String>) {
        if (cutTime <= beginTime || cutTime >= endTime || leftId == rightId) return
        val covered = turns.filter { overlapMs(beginTime, endTime, it.beginTime, it.endTime) > 0 }
        val ids = covered.map { remap[it.evidenceKey] ?: it.speakerId }.toSet()
        if (ids.size != 1 || (leftId !in ids && rightId !in ids) || "UNKNOWN" in ids ||
            covered.any { it.overlap || it.secondaryEvidenceSpeakerIds.isNotEmpty() }) return
        val revised = turns.flatMap { turn ->
            val cuts = (listOf(turn.beginTime, turn.endTime) + listOf(beginTime, cutTime, endTime)
                .filter { it > turn.beginTime && it < turn.endTime }).sorted()
            cuts.zipWithNext { start, end ->
                if (start >= beginTime && end <= endTime) turn.copy(beginTime = start, endTime = end,
                    speakerId = if (start < cutTime) leftId else rightId,
                    confidence = if (start < cutTime) leftConfidence else rightConfidence,
                    evidenceKey = null)
                else turn.copy(beginTime = start, endTime = end)
            }
        }
        turns.clear()
        turns.addAll(revised)
    }

    fun applyEvidenceRemap(remap: Map<String, String>, fromTime: Int = 0,
        confidences: Map<String, Float> = emptyMap()): List<DiarizationTranscriptUpdate> {
        turns.filter { it.endTime >= fromTime }.forEach { turn ->
            turn.evidenceKey?.let {
                turn.speakerId = remap[it] ?: turn.speakerId
                turn.confidence = confidences[it] ?: turn.confidence
            }
            turn.secondaryEvidenceSpeakerIds = turn.secondaryEvidenceSpeakerIds.mapIndexed { index, speakerId ->
                remap[turn.secondaryEvidenceKeys.getOrNull(index)] ?: speakerId
            }
            turn.secondarySpeakerIds = turn.secondaryEvidenceSpeakerIds.filter { it != turn.speakerId }.distinct()
        }
        return refreshUtterances { it.endTime >= fromTime }
    }

    fun applySpeakerRemap(remap: Map<String, String>, fromTime: Int = 0): List<DiarizationTranscriptUpdate> {
        turns.filter { it.endTime >= fromTime }.forEach { turn ->
            turn.speakerId = remap[turn.speakerId] ?: turn.speakerId
            turn.secondaryEvidenceSpeakerIds = turn.secondaryEvidenceSpeakerIds.map { remap[it] ?: it }
            turn.secondarySpeakerIds = turn.secondaryEvidenceSpeakerIds.filter { it != turn.speakerId }.distinct()
        }
        return refreshUtterances { it.endTime >= fromTime }
    }

    // Internal alignment evidence for bounded UNKNOWN backfill, never public pieces.
    fun finalUtterances(throughTime: Int = Int.MAX_VALUE): List<DiarizedTranscriptUtterance> = utterances.filter { it.audioEndTime <= throughTime }.flatMap { utterance ->
        val boundaries = if (utterance.tokens.isNotEmpty() &&
            utterance.tokens.size == utterance.tokenTimesMs.size
        ) tokenTextBoundaries(utterance.tokens, utterance.text) else null
        if (boundaries == null) {
            listOf(unsplit(utterance))
        } else {
            val split = splitByTokenSpeaker(utterance, boundaries)
            if (split.joinToString("") { it.text } == utterance.text) split else listOf(unsplit(utterance))
        }
    }

    /** 返回当前已到达 ASR 句子的起止及句内标点边界时间戳（ms），用于引导长声纹轨道在真实停顿处切分。 */
    fun sentenceBoundaryTimesMs(): List<Int> {
        if (utterances.isEmpty()) return emptyList()
        val times = sortedSetOf<Int>()
        for (utterance in utterances) {
            times += utterance.beginTime
            times += utterance.endTime
            val units = punctuationUnits(utterance, exactAlignment(utterance))
            for (unit in units) {
                times += unit.beginTime
                times += unit.endTime
            }
        }
        return times.toList()
    }

    /**
     * [beginMs, endMs] 内有没有 ASR 语音证据：任一 token 的发射时间落在区间内（允许
     * [MAX_TOKEN_EMISSION_LAG_MS] 的发射滞后）；没有 token 时间的 final 按整句区间相交算。
     * 供声纹身份分配把关：没有证据的分割轨道不开新身份（客户 #29）。
     */
    fun hasTokenEvidence(beginMs: Int, endMs: Int): Boolean = utterances.any { utterance ->
        if (utterance.tokenTimesMs.isNotEmpty()) {
            utterance.tokenTimesMs.any { it >= beginMs && it <= endMs + MAX_TOKEN_EMISSION_LAG_MS }
        } else {
            overlapMs(beginMs, endMs, utterance.beginTime, utterance.endTime) > 0
        }
    }

    /** 本次会话到目前为止解析出的已知身份；单人会话判定用它。 */
    private fun knownSpeakerIds(): Set<String> = turns.mapNotNull { turn ->
        turn.speakerId.takeIf { it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" }
    }.toSet()

    /**
     * 原文到定稿文本的对齐（鸿蒙 `alignmentTo`）：token 能与定稿文本逐字对齐（只允许插入标点/空白）时
     * 每个 token 边界都是一对；否则用 ITN 来源范围把原文切成改写单元，单元整体与定稿文本对齐，单元内部
     * 不可再分。两者都对不上时返回 null，本句既不切分也不按标点切单元。
     */
    private fun exactAlignment(utterance: StoredUtterance): TextAlignment? {
        if (utterance.tokens.isEmpty() || utterance.tokens.size != utterance.tokenTimesMs.size ||
            utterance.tokens.joinToString("") != utterance.rawText) return null
        tokenTextBoundaries(utterance.tokens, utterance.text)?.let {
            return TextAlignment(tokenOffsets(utterance.tokens), it)
        }
        val normalization = utterance.textNormalization ?: return null
        if (normalization.spans.isEmpty()) return null
        val sourceOffsets = mutableListOf(0)
        val pieces = mutableListOf<String>()
        var textEnd = 0
        for (span in normalization.spans) {
            if (span.sourceBegin != sourceOffsets.last() || span.textBegin != textEnd ||
                span.sourceEnd <= span.sourceBegin || span.sourceEnd > utterance.rawText.length ||
                span.textEnd <= span.textBegin || span.textEnd > normalization.text.length) return null
            // 偏移必须落在完整的 Unicode 字符边界上，不能切开代理对。
            if (utterance.rawText.getOrNull(span.sourceEnd)?.isLowSurrogate() == true ||
                normalization.text.getOrNull(span.textEnd)?.isLowSurrogate() == true) return null
            sourceOffsets += span.sourceEnd
            pieces += normalization.text.substring(span.textBegin, span.textEnd)
            textEnd = span.textEnd
        }
        if (sourceOffsets.last() != utterance.rawText.length || textEnd != normalization.text.length) return null
        val textOffsets = tokenTextBoundaries(pieces, utterance.text) ?: return null
        return TextAlignment(sourceOffsets, textOffsets)
    }

    private fun tokenOffsets(tokens: List<String>): List<Int> {
        val offsets = ArrayList<Int>(tokens.size + 1)
        offsets += 0
        for (token in tokens) offsets += offsets.last() + token.length
        return offsets
    }

    /** 与鸿蒙 sourceAssignments 同义：按 token 说话人在 rawText 上切分，不合并同人相邻片段。 */
    private fun sourceAssignments(utterance: StoredUtterance): List<DiarizedTranscriptUtterance> {
        if (utterance.tokens.isEmpty() || utterance.tokens.size != utterance.tokenTimesMs.size ||
            utterance.tokens.joinToString("") != utterance.rawText) return listOf(unsplit(utterance))
        return splitByTokenSpeaker(utterance.copy(text = utterance.rawText), tokenOffsets(utterance.tokens), merge = false)
    }

    /**
     * 鸿蒙 `punctuationUnits` 的移植：一条 ASR final 按句内标点（，。！？；）切成显示单元。
     *
     * 会议里问答衔接没有 ≥vadEnd 的停顿时，一条 final 会同时装下"主持人问 + 受访者答"（客户 12-02
     * 会议室双人语料一句 10～40 s）；整句跨两个人按契约只能给 -1。鸿蒙自 3f6c2189 起先按标点切单元再逐单元
     * 归属，安卓此前一条 final 只出一条 utterance，于是 16 句 15 句未分配。切点只落在 token 边界、只用
     * 已有归属，不重跑邻接推断；对不回 token 的改写句（ITN）不切。
     */
    private fun punctuationUnits(
        utterance: StoredUtterance,
        alignment: TextAlignment?,
        parts: List<DiarizedTranscriptUtterance> = emptyList(),
    ): List<StoredUtterance> {
        if (alignment == null || alignment.sourceOffsets.size != alignment.textOffsets.size) return listOf(utterance)
        val tokenOffsets = tokenOffsets(utterance.tokens)
        val textOffsets = alignment.textOffsets
        val punctuation = mutableListOf(0 to 0)
        for (index in 1 until textOffsets.size - 1) {
            // 只在 token 边界上切；ITN 改写单元内部没有边界，整体留在同一单元里。
            val tokenIndex = tokenOffsets.indexOf(alignment.sourceOffsets[index])
            if (tokenIndex <= 0) continue
            val clause = utterance.text.substring(textOffsets[index - 1], textOffsets[index])
            if (PUNCTUATION_CUT.containsMatchIn(clause) && textOffsets[index] < utterance.text.length) {
                punctuation += tokenIndex to textOffsets[index]
            }
        }
        punctuation += utterance.tokens.size to utterance.text.length
        val cuts = withSpeakerChangeCuts(utterance, parts, alignment, tokenOffsets, punctuation)
        if (cuts.size == 2) return listOf(utterance)
        return cuts.zipWithNext().mapIndexed { index, (cut, next) ->
            val start = cut.first
            val end = next.first
            utterance.copy(
                utteranceId = if (index == 0) utterance.utteranceId else "${utterance.utteranceId}.${index + 1}",
                text = utterance.text.substring(cut.second, next.second),
                rawText = utterance.tokens.subList(start, end).joinToString(""),
                tokens = utterance.tokens.subList(start, end),
                tokenTimesMs = utterance.tokenTimesMs.subList(start, end),
                beginTime = if (start == 0) utterance.beginTime else utterance.tokenTimesMs[start],
                endTime = if (end == utterance.tokens.size) utterance.endTime else utterance.tokenTimesMs[end],
            )
        }
    }

    /**
     * 句内换人（鸿蒙 `withSpeakerChangeCuts` 的移植）：问答之间没有标点时（"家里现在常住几个人三个"），一个
     * 标点单元里的 token 归属从 P 换到 Q，整单元按契约只能给 UNKNOWN。声学上确有换人时在 Q 的首 token 处
     * 再切一刀，两段各走单元归属：单元内恰好两段已知归属 P → Q（无 UNKNOWN、无推断），两侧各有不少于
     * [MIN_SPEAKER_CHANGE_SIDE_TOKENS] 个 token 且有 token 落在本人单独说话的轨道里，离换人点最近的这两条轨道
     * 是不同的 Sortformer 槽位（[SpeakerTimelineTurn.modelSpeakerId]）。
     * 同一槽位只是身份编号变了（声纹身份在窗口边界重映射，三人声纹模式常见，切点常落在词中间）不是换人，
     * 不切；没有槽位信息、一方只在重叠段里出现或切点不是文本对齐边界时也不切。
     */
    private fun withSpeakerChangeCuts(
        utterance: StoredUtterance,
        parts: List<DiarizedTranscriptUtterance>,
        alignment: TextAlignment,
        tokenOffsets: List<Int>,
        cuts: List<Pair<Int, Int>>,
    ): List<Pair<Int, Int>> {
        data class Run(val speakerId: String, val begin: Int, val end: Int, val inferred: Boolean)
        val runs = mutableListOf<Run>()
        var offset = 0
        for (part in parts) {
            val begin = tokenOffsets.indexOf(offset)
            offset += part.rawText.length
            val end = tokenOffsets.indexOf(offset)
            if (begin < 0 || end <= begin) return cuts
            runs += Run(part.speakerId, begin, end, part.speakerInferred)
        }
        if (runs.size < 2 || offset != utterance.rawText.length) return cuts
        val known = { id: String -> id != "UNKNOWN" && id != "UNKNOWN_SECONDARY" }
        val result = mutableListOf(cuts.first())
        for (index in 1 until cuts.size) {
            val start = cuts[index - 1].first
            val end = cuts[index].first
            val inside = runs.filter { it.begin < end && it.end > start }
            if (inside.size == 2 && inside.all { known(it.speakerId) && !it.inferred } &&
                inside[0].speakerId != inside[1].speakerId
            ) {
                val (left, right) = inside
                val sideTokens = minOf(right.begin - maxOf(left.begin, start), minOf(right.end, end) - right.begin)
                val boundary = alignment.sourceOffsets.indexOf(tokenOffsets[right.begin])
                val textOffset = if (boundary > 0) alignment.textOffsets[boundary] else -1
                val leftSlot = soloSlotNearChange(utterance, left.speakerId, maxOf(left.begin, start), right.begin, fromEnd = true)
                val rightSlot = soloSlotNearChange(utterance, right.speakerId, right.begin, minOf(right.end, end), fromEnd = false)
                if (sideTokens >= MIN_SPEAKER_CHANGE_SIDE_TOKENS &&
                    textOffset > cuts[index - 1].second && textOffset < cuts[index].second && leftSlot != null && rightSlot != null && leftSlot != rightSlot
                ) {
                    result += right.begin to textOffset
                }
            }
            result += cuts[index]
        }
        return result
    }

    /** [from, to) 内离换人点最近、落在 [speakerId] 单独说话轨道里的 token 所在轨道的 Sortformer 槽位；与 [turnAt] 同取最后加入的覆盖轨道。 */
    private fun soloSlotNearChange(utterance: StoredUtterance, speakerId: String, from: Int, to: Int, fromEnd: Boolean): String? {
        val order = if (fromEnd) (to - 1 downTo from) else (from until to)
        for (token in order) {
            val time = utterance.tokenTimesMs[token]
            val turn = turns.asReversed().find { time >= it.beginTime && time < it.endTime } ?: continue
            if (turn.speakerId == speakerId && !turn.overlap && turn.secondarySpeakerIds.all { it == speakerId }) {
                return turn.modelSpeakerId
            }
        }
        return null
    }

    fun sentenceUtterances(throughTime: Int = Int.MAX_VALUE): List<DiarizedTranscriptUtterance> {
        val result = mutableListOf<DiarizedTranscriptUtterance>()
        for (original in utterances.filter { it.audioEndTime <= throughTime }) {
            // 对齐与邻接推断在原生 utterance 内只做一次；标点切分只选用已有归属，绝不重跑推断。
            val alignment = exactAlignment(original)
            val aligned = if (alignment == null) listOf(unsplit(original)) else sourceAssignments(original)
            var sourceOffset = 0
            val units = punctuationUnits(original, alignment, if (alignment == null) emptyList() else aligned).map { unit ->
                val sourceBegin = sourceOffset
                sourceOffset += unit.rawText.length
                var partOffset = 0
                val parts = aligned.filter { part ->
                    val partBegin = partOffset
                    partOffset += part.rawText.length
                    partBegin < sourceOffset && partOffset > sourceBegin
                }
                // 单元区间与鸿蒙契约一致：从首 token 到下一单元首 token（末尾单元到句末）。换人点落在
                // 两个 token 的发射间隔里时，本单元会同时碰到两人的轨道而给 UNKNOWN，两端相同
                // （见 test_harmony_speaker_diarization_session 的 punctuation 契约），不在本端单独放宽。
                val resolution = resolveTurns(unit.beginTime, unit.endTime, original.beginTime, original.endTime)
                val coveredTurns = turns.filter { overlapMs(unit.beginTime, unit.endTime, it.beginTime, it.endTime) > 0 }
                // 推断出来的句尾可能在本单元里没有声学轨道，它的归属来自原句的有界推断。
                val partOwners = parts.map { it.speakerId }.filter { it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" }
                val participants = (resolution.participants + partOwners).toSortedSet()
                // Secondary voices only, kept apart from primaries: a retained primary
                // still has to publish the other voice this sentence observed.
                val observedSecondaries = resolution.secondaries.toSortedSet()
                val known = participants.filter { it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" }
                // An unidentified secondary voice does not establish a different primary,
                // so it must not strip a display sentence whose own acoustic turns and
                // tokens already name one speaker. A known secondary or an overlap with
                // no named source still blocks, and the marker itself stays in `overlap`.
                // 同一个人被 Sortformer 同时放进两个槽位时，次说话人会标成与主说话人同一个身份；
                // 那不是"这句还有别人"，不能因此阻断整句归属（缺陷 #77：单人听写落到"其他角色"）。
                val singleKnown = if (known.size == 1) known.single() else null
                val allUnknownAreSameSlotShort = singleKnown != null && resolution.unknown.isNotEmpty() &&
                    resolution.unknown.all { isSameSlotShortUnknown(it, singleKnown, coveredTurns) }
                val unanimous = singleKnown != null && !resolution.blocked && resolution.bounded && parts.isNotEmpty() &&
                    (parts.all { it.speakerId == singleKnown } ||
                        (allUnknownAreSameSlotShort && parts.any { it.speakerId == singleKnown } &&
                            parts.all { it.speakerId == singleKnown || it.speakerId == "UNKNOWN" }))
                val owner = if (unanimous) singleKnown else handoffTailOwner(unit, parts, resolution)
                val single = owner != null
                val inferred = parts.any { it.speakerInferred } || (single && resolution.unknown.isNotEmpty())
                DiarizedTranscriptUtterance(
                    utteranceId = unit.utteranceId, sourceUtteranceId = original.utteranceId,
                    rawText = unit.rawText, text = unit.text,
                    beginTime = unit.beginTime, endTime = unit.endTime,
                    speakerId = owner ?: "UNKNOWN",
                    // Keep the unidentified secondary even when the primary is kept: the
                    // sentence observed another voice, and that must not be swallowed.
                    secondarySpeakerIds = if (owner != null) observedSecondaries.filter { it != owner }
                        else participants.toList(),
                    confidence = if (single && !inferred) parts.minOf { it.confidence } else 0f,
                    overlap = resolution.overlap, speakerInferred = inferred,
                )
            }
            // 同一原句里相邻、同人、同重叠标记、时间相接的单元合回一条，标点不制造多余的句子。
            for (part in units) {
                val previous = result.lastOrNull()
                if (previous != null && previous.sourceUtteranceId == part.sourceUtteranceId &&
                    previous.endTime == part.beginTime && previous.speakerId == part.speakerId &&
                    previous.overlap == part.overlap && previous.secondarySpeakerIds == part.secondarySpeakerIds
                ) {
                    result[result.lastIndex] = previous.copy(
                        text = previous.text + part.text, rawText = previous.rawText + part.rawText,
                        endTime = part.endTime, confidence = min(previous.confidence, part.confidence),
                        speakerInferred = previous.speakerInferred || part.speakerInferred,
                    )
                } else {
                    result += part
                }
            }
        }
        return result
    }

    /**
     * 公开窗口项（鸿蒙 `aggregatedUtterances` 的移植）：相邻 ASR final 的句子单元，在同一已确认角色
     * 连续发言、中间没有其他已确认角色插话时合为一项；UNKNOWN 单元不参与合并。`sourceUtteranceIds`
     * 列出全部来源 final，调用方据此替换临时句子。
     */
    fun aggregatedUtterances(throughTime: Int = Int.MAX_VALUE): List<DiarizedTranscriptUtterance> {
        val result = mutableListOf<DiarizedTranscriptUtterance>()
        for (unit in sentenceUtterances(throughTime)) {
            val part = unit.copy(sourceUtteranceIds = listOf(unit.sourceUtteranceId))
            val previous = result.lastOrNull()
            if (previous == null || !continuesSpeaker(previous, part)) {
                result += part
                continue
            }
            result[result.lastIndex] = previous.copy(
                rawText = previous.rawText + part.rawText, text = previous.text + part.text,
                endTime = part.endTime, confidence = min(previous.confidence, part.confidence),
                overlap = previous.overlap || part.overlap,
                speakerInferred = previous.speakerInferred || part.speakerInferred,
                secondarySpeakerIds = (previous.secondarySpeakerIds + part.secondarySpeakerIds).distinct().sorted(),
                sourceUtteranceIds = if (part.sourceUtteranceId in previous.sourceUtteranceIds) previous.sourceUtteranceIds
                    else previous.sourceUtteranceIds + part.sourceUtteranceId,
            )
        }
        return result
    }

    private fun continuesSpeaker(previous: DiarizedTranscriptUtterance, part: DiarizedTranscriptUtterance): Boolean {
        if (previous.speakerId == "UNKNOWN" || part.speakerId != previous.speakerId) return false
        if (part.beginTime < previous.endTime) return false
        // Another confirmed voice between the two sentences ends the paragraph even
        // when it produced no recognised text of its own. UNKNOWN does not.
        return turns.none { turn ->
            overlapMs(previous.endTime, part.beginTime, turn.beginTime, turn.endTime) > 0 &&
                ((turn.speakerId != previous.speakerId && turn.speakerId != "UNKNOWN") ||
                    turn.secondarySpeakerIds.any { it != previous.speakerId && it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" })
        }
    }

    fun commitThrough(endTime: Int): List<DiarizedTranscriptUtterance> {
        val result = sentenceUtterances(endTime)
        utterances.removeAll { it.audioEndTime <= endTime }
        val retainFrom = minOf(endTime, utterances.minOfOrNull { it.beginTime } ?: endTime)
        val retained = turns.filter { it.endTime > retainFrom }.map {
            it.copy(beginTime = maxOf(it.beginTime, retainFrom))
        }
        turns.clear()
        turns.addAll(retained)
        return result
    }

    fun allTurns(): List<SpeakerTimelineTurn> = turns.map {
        it.copy(secondarySpeakerIds = it.secondarySpeakerIds.toList(),
            secondaryEvidenceKeys = it.secondaryEvidenceKeys.toList(),
            secondaryEvidenceSpeakerIds = it.secondaryEvidenceSpeakerIds.toList())
    }

    private data class Assignment(
        val speakerId: String,
        val secondarySpeakerIds: List<String>,
        val confidence: Float,
    )

    /** 按声学轨道算一句的归属；句子归属与角色更新共用这一套规则，避免两处结论不一致。 */
    private class TurnResolution(
        val participants: List<String>,
        val known: List<String>,
        val secondaries: List<String>,
        val overlap: Boolean,
        val blocked: Boolean,
        val bounded: Boolean,
        val unknown: List<SpeakerTimelineTurn>,
        val confidence: Float,
    )

    private fun resolveTurns(
        beginTime: Int,
        endTime: Int,
        originalBegin: Int = beginTime,
        originalEnd: Int = endTime,
    ): TurnResolution {
        val covered = turns.filter { overlapMs(beginTime, endTime, it.beginTime, it.endTime) > 0 }
        val participants = covered.flatMap { listOf(it.speakerId) + it.secondarySpeakerIds }.toSortedSet()
        val known = participants.filter { it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" }
        val overlap = covered.any { it.overlap || it.secondarySpeakerIds.isNotEmpty() }
        val unknown = covered.filter { it.speakerId == "UNKNOWN" }.sortedBy { it.beginTime }
        // 无界 UNKNOWN 按原生 utterance 整句统计（标点不能把一段 5.5 s 的 UNKNOWN 切成几段"有界"），
        // 但只有与本显示单元相交的那一段才阻断本单元（与鸿蒙相同）。
        val originalUnknown = turns.filter { it.speakerId == "UNKNOWN" &&
            overlapMs(originalBegin, originalEnd, it.beginTime, it.endTime) > 0 }.sortedBy { it.beginTime }
        var unknownBegin = -1
        var unknownEnd = -1
        var bounded = true
        for (turn in originalUnknown) {
            val begin = maxOf(originalBegin, turn.beginTime)
            val end = minOf(originalEnd, turn.endTime)
            if (begin > unknownEnd) unknownBegin = begin
            unknownEnd = maxOf(unknownEnd, end)
            if (unknownEnd - unknownBegin > 2_500 && overlapMs(beginTime, endTime, unknownBegin, unknownEnd) > 0) bounded = false
        }
        val sessionSpeakers = knownSpeakerIds()
        val singleSpeakerSession = sessionSpeakers.size <= 1
        val blocked = !singleSpeakerSession && covered.any { turn ->
            val others = turn.secondarySpeakerIds.filter { id -> id != turn.speakerId }
            val sameSpeakerOverlap = turn.secondarySpeakerIds.isNotEmpty() && others.isEmpty()
            blocksBackfill(others, turn.overlap && !sameSpeakerOverlap)
        }
        val confidence = covered.minOfOrNull { it.confidence } ?: 0f
        return TurnResolution(
            participants.toList(), known, covered.flatMap { it.secondarySpeakerIds }.toSortedSet().toList(),
            overlap, blocked, bounded, unknown, confidence,
        )
    }

    /**
     * 换人交接的句尾重叠：本单元每个 token 都归同一个已知说话人 P，首 token 落在 P 单独说话的轨道里，
     * 首末 token 之间只有 P 自己的轨道或主说话人是 P 的重叠段，且重叠不超过 [HANDOFF_MAX_OVERLAP_SHARE] 与
     * [HANDOFF_MAX_OVERLAP_MS] 中较大者，别人只出现在末 token 之后——那是下一单元的开头（单元区间按契约
     * 延伸到下一单元首 token；没有交接段、别人紧接着开口时同理）。此时本单元归 P，重叠标记与次说话人照常
     * 发布。一开口就在重叠里、超过上限的重叠、重叠之后 P 又单独说话（别人中途插入）、别人的轨道落在首末
     * token 之间（短插话）或单元里有 UNKNOWN 轨道时，仍按原规则不给单一归属。
     */
    private fun isSameSlotShortUnknown(
        turn: SpeakerTimelineTurn,
        owner: String,
        covered: List<SpeakerTimelineTurn>,
    ): Boolean {
        if (turn.speakerId != "UNKNOWN" || turn.overlap || turn.secondarySpeakerIds.isNotEmpty()) return false
        if (turn.endTime - turn.beginTime > SHORT_SAME_SLOT_UNKNOWN_MS) return false
        val slot = turn.modelSpeakerId ?: return false
        return covered.any {
            it.speakerId == owner && !it.overlap &&
                it.secondarySpeakerIds.all { s -> s == owner } && it.modelSpeakerId == slot
        }
    }

    private fun handoffTailOwner(unit: StoredUtterance, parts: List<DiarizedTranscriptUtterance>,
        resolution: TurnResolution): String? {
        if (!resolution.bounded || parts.isEmpty() || unit.tokenTimesMs.isEmpty()) return null
        val owner = parts.first().speakerId
        if (owner == "UNKNOWN" || owner == "UNKNOWN_SECONDARY") return null
        val allSameOwner = parts.all { it.speakerId == owner }
        val trailingSingleTokenLag = !allSameOwner && parts.size >= 2 &&
            unit.tokenTimesMs.size >= MIN_SPEAKER_CHANGE_SIDE_TOKENS + 1 &&
            parts.dropLast(1).all { it.speakerId == owner } &&
            parts.last().speakerId != "UNKNOWN" && parts.last().speakerId != "UNKNOWN_SECONDARY" &&
            parts.last().rawText.replace(TRAILING_PUNCT_REGEX, "").length <= 1
        if (!allSameOwner && !trailingSingleTokenLag) return null
        val firstToken = unit.tokenTimesMs.first()
        val lastToken = unit.tokenTimesMs.last()
        val handoffBoundaryToken = if (trailingSingleTokenLag) unit.tokenTimesMs[unit.tokenTimesMs.size - 2] else lastToken
        val covered = turns.filter { overlapMs(unit.beginTime, unit.endTime, it.beginTime, it.endTime) > 0 }
        if (trailingSingleTokenLag) {
            val ownerEnd = covered.filter { it.speakerId == owner }.maxOfOrNull { it.endTime } ?: return null
            if (lastToken - ownerEnd > MAX_TOKEN_EMISSION_LAG_MS) return null
        }
        val opensAlone = covered.any { turn -> turn.speakerId == owner && !turn.overlap &&
            turn.secondarySpeakerIds.all { it == owner } && firstToken >= turn.beginTime && firstToken < turn.endTime }
        if (!opensAlone) return null
        val overlapMsInSpeech = covered.filter { it.overlap }.sumOf { overlapMs(firstToken, handoffBoundaryToken, it.beginTime, it.endTime) }
        if (overlapMsInSpeech > maxOf((handoffBoundaryToken - firstToken) * HANDOFF_MAX_OVERLAP_SHARE, HANDOFF_MAX_OVERLAP_MS.toDouble())) return null
        // 交接只能是"P 单独 → P 与别人重叠 → 别人"：重叠之后 P 又单独说话超过帧级抖动容限，
        // 或后面没有紧接其他说话人的交接轨道时，视为别人中途插进来的真实重叠；
        // ≤ HANDOFF_TAIL_SOLO_FLICKER_MS 的短回弹且紧接换人轨道才视作换人边界抖动。
        val firstOverlap = covered.filter { it.overlap }.minOfOrNull { it.beginTime }
        if (firstOverlap != null) {
            val soloAfterOverlapMs = covered
                .filter { it.speakerId == owner && !it.overlap && it.beginTime >= firstOverlap }
                .sumOf { overlapMs(unit.beginTime, unit.endTime, it.beginTime, it.endTime) }
            val hasFollowingOther = soloAfterOverlapMs > 0 && turns.any {
                it.beginTime >= firstOverlap && it.beginTime <= unit.endTime + MAX_TOKEN_EMISSION_LAG_MS &&
                    it.speakerId != owner && it.speakerId != "UNKNOWN" && it.speakerId != "UNKNOWN_SECONDARY"
            }
            if (soloAfterOverlapMs > HANDOFF_TAIL_SOLO_FLICKER_MS || (soloAfterOverlapMs > 0 && !hasFollowingOther)) {
                return null
            }
        }
        val clean = covered.all { turn ->
            when {
                turn.speakerId == "UNKNOWN" -> isSameSlotShortUnknown(turn, owner, covered)
                turn.speakerId == owner -> turn.overlap || turn.secondarySpeakerIds.all { it == owner }
                else -> turn.beginTime >= handoffBoundaryToken
            }
        }
        return if (clean) owner else null
    }

    private fun assignmentFor(beginTime: Int, endTime: Int): Assignment {
        // 更新通道比"句子显示"更保守：只要还看到未定的次说话人，就不给出确定身份，
        // 这与契约测试 unidentifiedSecondaryKeepsTheUnanimousPrimary 一致。
        // 只放开两条：#77 需要的"同人次说话人不算冲突"与"单人会话的重叠标记是误报"。
        val participants = sortedSetOf<String>()
        var overlap = false
        var unidentified = false
        var confidence = 1f
        turns.forEach { turn ->
            if (overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) <= 0) return@forEach
            participants += turn.speakerId
            participants += turn.secondarySpeakerIds
            val others = turn.secondarySpeakerIds.filter { it != turn.speakerId }
            if (others.any { it == "UNKNOWN" || it == "UNKNOWN_SECONDARY" }) unidentified = true
            val sameSpeakerOverlap = turn.secondarySpeakerIds.isNotEmpty() && others.isEmpty()
            overlap = overlap || (turn.overlap && !sameSpeakerOverlap) || others.isNotEmpty()
            confidence = minOf(confidence, turn.confidence)
        }
        val singleSpeakerSession = knownSpeakerIds().size <= 1
        val effectiveOverlap = overlap && !singleSpeakerSession
        val single = participants.size == 1 && "UNKNOWN" !in participants &&
            "UNKNOWN_SECONDARY" !in participants && !effectiveOverlap && !unidentified
        val speakerId = if (single) participants.single() else "UNKNOWN"
        return Assignment(
            speakerId,
            if (single) emptyList() else participants.toList(),
            if (single) confidence else 0f,
        )
    }

    private fun refreshUtterances(predicate: (StoredUtterance) -> Boolean): List<DiarizationTranscriptUpdate> {
        val updates = mutableListOf<DiarizationTranscriptUpdate>()
        utterances.filter(predicate).forEach { utterance ->
            val assignment = assignmentFor(utterance.beginTime, utterance.endTime)
            if (
                assignment.speakerId == utterance.speakerId &&
                assignment.secondarySpeakerIds == utterance.secondarySpeakerIds
            ) return@forEach
            utterance.speakerId = assignment.speakerId
            utterance.secondarySpeakerIds = assignment.secondarySpeakerIds
            utterance.revision += 1
            updates += updateFor(utterance, assignment.confidence)
        }
        return updates
    }

    private fun updateFor(utterance: StoredUtterance, confidence: Float) = DiarizationTranscriptUpdate(
        utterance.utteranceId,
        utterance.revision,
        utterance.speakerId,
        utterance.secondarySpeakerIds.toList(),
        utterance.beginTime,
        utterance.endTime,
        confidence,
    )

    // Streaming ASR stamps a token when it is emitted, after its audio. A token in a
    // non-speech gap therefore belongs to the known speech that ended just before it,
    // within the measured emission lag. Ambiguous or UNKNOWN speech stays unowned, and
    // so does overlapped speech: several voices end together, so the bounded backfill decides.
    private fun turnAt(timeMs: Int): SpeakerTimelineTurn? {
        turns.asReversed().find { timeMs >= it.beginTime && timeMs < it.endTime }?.let { return it }
        // A turn cut at the inferred-evidence end did not necessarily end there.
        if (timeMs > evidenceEndTime) return null
        val previousEnd = turns.filter { it.endTime <= timeMs }.maxOfOrNull { it.endTime } ?: return null
        if (timeMs - previousEnd > MAX_TOKEN_EMISSION_LAG_MS) return null
        val ending = turns.filter { it.endTime == previousEnd }
        if (ending.any { it.overlap || it.secondarySpeakerIds.isNotEmpty() }) return null
        return ending.distinctBy { it.speakerId }.singleOrNull()
            ?.takeIf { it.speakerId != "UNKNOWN" && it.speakerId != "UNKNOWN_SECONDARY" }
    }


    // Mirrors sherpa's BBPE alphabet/spacing; require byte-exact agreement with rawText.
    private fun decodedTranscriptTokens(rawText: String, tokens: List<String>,
        times: List<Int>): Pair<List<String>, List<Int>>? {
        if (tokens.size != times.size || tokens.joinToString("") == rawText) return null
        val alphabet = "ĀāĂăĄąĆćĈĉĊċČčĎďĐđĒēĔĕĖėĘęĚěĜĝĞğ !\"#\$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~ĠġĢģĤĥĦħĨĩĪīĬĭĮįİıĴĵĶķĸĹĺĻļĽľŁłŃńŅņŇňŊŋŌōŎŏŐőŒœŔŕŖŗŘřŚśŜŝŞşŠšŢţŤťŦŧŨũŪūŬŭŮůŰűŲųŴŵŶŷŸŹźŻżŽžƀƁƂƃƄƅƆƇƈƉƊƋƌƍƎƏƐƑƒƓƔƕƖƗƘƙƚƛƜƝƞƟƠơƢƣƤƥƦ"
        val bytes = mutableListOf<Int>()
        val owners = mutableListOf<Int>()
        tokens.forEachIndexed { index, token ->
            for (character in token) {
                if (character == '▁') {
                    if ((bytes.lastOrNull() ?: -1) in 33..126) {
                        bytes += 32
                        owners += times[index]
                    }
                    continue
                }
                val value = if (character == '⁇') 32 else alphabet.indexOf(character)
                if (value < 0) return null
                bytes += value
                owners += times[index]
            }
        }
        val decoded = mutableListOf<String>()
        val decodedTimes = mutableListOf<Int>()
        var byteOffset = 0
        var index = 0
        while (index < rawText.length) {
            val point = rawText.codePointAt(index)
            if (point in 0xD800..0xDFFF) return null
            val width = Character.charCount(point)
            val character = rawText.substring(index, index + width)
            val encoded = character.toByteArray(Charsets.UTF_8)
            encoded.forEachIndexed { part, value ->
                if (bytes.getOrNull(byteOffset + part) != (value.toInt() and 255)) return null
            }
            decoded += character
            decodedTimes += owners[byteOffset]
            byteOffset += encoded.size
            index += width
        }
        return if (byteOffset == bytes.size) decoded to decodedTimes else null
    }

    // Match Harmony CT spacing rules; lexical rewrites still require provenance.
    private fun tokenTextBoundaries(tokens: List<String>, text: String): List<Int>? {
        val inserted = " ,.!?，。！？、;；:：\t\r\n"
        val boundaries = mutableListOf(0)
        var cursor = 0
        for ((index, token) in tokens.withIndex()) {
            if (token.isEmpty()) return null
            for ((character, value) in token.withIndex()) {
                val beforeInserted = cursor
                while (cursor < text.length && text[cursor] != value && text[cursor] in inserted) cursor++
                val matches = cursor < text.length && text[cursor] == value
                // CT drops separators except between ASCII characters; punctuation
                // may replace a separator without consuming the next lexical character.
                val replacedSpace = !matches && value in " \t\r\n" &&
                    (cursor == 0 || text.substring(beforeInserted, cursor).any { it in ",.!?，。！？、;；:：" } ||
                        !(cursor > 0 && cursor < text.length &&
                            text[cursor - 1].code < 0x80 && text[cursor].code < 0x80))
                if (!matches && !replacedSpace) return null
                if (index > 0 && character == 0) boundaries += cursor
                if (matches) cursor++
            }
        }
        while (cursor < text.length && text[cursor] in inserted) cursor++
        if (cursor != text.length) return null
        boundaries += cursor
        return boundaries
    }

    private fun splitByTokenSpeaker(
        utterance: StoredUtterance,
        textBoundaries: List<Int>,
        merge: Boolean = true,
    ): List<DiarizedTranscriptUtterance> {
        val result = mutableListOf<DiarizedTranscriptUtterance>()
        var groupStart = 0
        var active = turnAt(utterance.tokenTimesMs[0])
        for (index in 1..utterance.tokens.size) {
            val next = if (index < utterance.tokens.size) turnAt(utterance.tokenTimesMs[index]) else null
            val same = index < utterance.tokens.size &&
                (next?.speakerId ?: "UNKNOWN") == (active?.speakerId ?: "UNKNOWN")
            if (same) continue
            val begin = if (groupStart == 0) utterance.beginTime else utterance.tokenTimesMs[groupStart]
            val end = if (index < utterance.tokens.size) utterance.tokenTimesMs[index] else utterance.endTime
            // Secondary changes annotate speech instead of splitting the primary
            // speaker's words. allTurns() retains their exact time intervals.
            val secondary = (active?.secondarySpeakerIds ?: emptyList()).toMutableSet()
            var overlap = active?.overlap ?: secondary.isNotEmpty()
            for (turn in turns) {
                if (overlapMs(begin, end, turn.beginTime, turn.endTime) <= 0) continue
                secondary.addAll(turn.secondarySpeakerIds.filter {
                    it != (active?.speakerId ?: "UNKNOWN") || (active?.speakerId ?: "UNKNOWN") == "UNKNOWN"
                })
                overlap = overlap || turn.overlap || turn.secondarySpeakerIds.isNotEmpty()
            }
            val text = utterance.tokens.subList(groupStart, index).joinToString("")
            result += DiarizedTranscriptUtterance(
                utteranceId = if (result.isEmpty()) utterance.utteranceId else "${utterance.utteranceId}.${result.size + 1}",
                sourceUtteranceId = utterance.utteranceId,
                rawText = text,
                text = utterance.text.substring(textBoundaries[groupStart], textBoundaries[index]),
                beginTime = begin,
                endTime = end,
                speakerId = active?.speakerId ?: "UNKNOWN",
                secondarySpeakerIds = secondary.toList(),
                confidence = active?.confidence ?: 0f,
                overlap = overlap,
            )
            groupStart = index
            active = next
        }
        return backfillUnknown(result, merge)
    }

    private fun backfillUnknown(parts: List<DiarizedTranscriptUtterance>, merge: Boolean = true): List<DiarizedTranscriptUtterance> {
        // Fixed authorized backfill bound, independent of the inference hop; see
        // delivery/harmony-dingqiao/docs/UNKNOWN_SPEAKER_BACKFILL.md.
        val resolved = parts.mapIndexed { index, part ->
            val duration = part.endTime - part.beginTime
            if (part.speakerId != "UNKNOWN" || duration !in 0..2_500 || part.endTime > evidenceEndTime ||
                blocksBackfill(part.secondarySpeakerIds, part.overlap)) return@mapIndexed part
            val previous = parts.getOrNull(index - 1)
            val next = parts.getOrNull(index + 1)
            if (previous != null && next != null && previous.speakerId != next.speakerId) return@mapIndexed part
            if (listOfNotNull(previous, next).any { blocksBackfill(it.secondarySpeakerIds, it.overlap) }) {
                return@mapIndexed part
            }
            val speakerId = previous?.speakerId ?: next?.speakerId ?: return@mapIndexed part
            if (speakerId == "UNKNOWN") return@mapIndexed part
            var evidenceBegin = part.beginTime
            if (duration == 0) {
                // A terminal token may start at the public end timestamp. Only
                // recent acoustic support can attach this text to its neighbour.
                if (next != null || previous == null || previous.endTime != part.beginTime) return@mapIndexed part
                evidenceBegin = max(previous.beginTime, part.beginTime - 2_500)
                if (turns.none { it.speakerId == speakerId &&
                    overlapMs(evidenceBegin, part.endTime, it.beginTime, it.endTime) > 0 }) return@mapIndexed part
            }
            if (turns.any { overlapMs(evidenceBegin, part.endTime, it.beginTime, it.endTime) > 0 &&
                ((it.speakerId != "UNKNOWN" && it.speakerId != speakerId) ||
                    blocksBackfill(it.secondarySpeakerIds, it.overlap)) }) return@mapIndexed part
            part.copy(speakerId = speakerId, confidence = 0f, speakerInferred = true)
        }
        if (!merge) return resolved
        val merged = mutableListOf<DiarizedTranscriptUtterance>()
        for (part in resolved) {
            val previous = merged.lastOrNull()
            if (previous != null && previous.speakerId == part.speakerId) {
                merged[merged.lastIndex] = previous.copy(
                    rawText = previous.rawText + part.rawText,
                    text = previous.text + part.text,
                    endTime = part.endTime,
                    confidence = min(previous.confidence, part.confidence),
                    speakerInferred = previous.speakerInferred || part.speakerInferred,
                    overlap = previous.overlap || part.overlap,
                    secondarySpeakerIds = (previous.secondarySpeakerIds + part.secondarySpeakerIds).distinct(),
                )
            } else {
                merged += part.copy(utteranceId = if (merged.isEmpty()) part.sourceUtteranceId
                    else "${part.sourceUtteranceId}.${merged.size + 1}")
            }
        }
        return merged
    }

    private fun blocksBackfill(secondary: List<String>, overlap: Boolean): Boolean =
        secondary.any { it != "UNKNOWN" && it != "UNKNOWN_SECONDARY" } || (overlap && secondary.isEmpty())

    private fun unsplit(utterance: StoredUtterance): DiarizedTranscriptUtterance {
        val assignment = assignmentFor(utterance.beginTime, utterance.endTime)
        // 文本对不回 token（ITN / 词法改写没有来源记录）时，整句的归属只看声学：这句区间内
        // 只有一个已知角色、无重叠无未知，归属就是它，不需要逐字对齐——对齐只在要**切分**
        // 文字时才有意义。此前这里一律给 UNKNOWN，让填单场景里凡带数字、电话、证件号（必经
        // ITN 改写）的句子全部落成「其他角色」（客户 #29）。多人同句、重叠或未知仍按 assignmentFor 给 UNKNOWN。
        val owned = assignment.speakerId != "UNKNOWN"
        return DiarizedTranscriptUtterance(
            utterance.utteranceId,
            utterance.rawText,
            utterance.text,
            utterance.beginTime,
            utterance.endTime,
            if (owned) assignment.speakerId else "UNKNOWN",
            assignment.secondarySpeakerIds.toList(),
            if (owned) assignment.confidence else 0f,
            turns.any { it.overlap && overlapMs(utterance.beginTime, utterance.endTime, it.beginTime, it.endTime) > 0 },
        )
    }
}

private fun overlapMs(beginA: Int, endA: Int, beginB: Int, endB: Int): Int =
    max(0, min(endA, endB) - max(beginA, beginB))
