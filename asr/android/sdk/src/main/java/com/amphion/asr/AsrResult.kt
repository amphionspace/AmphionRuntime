package com.amphion.asr

/**
 * 一段识别结果（partial 或 final 通用）。
 *
 * 与 `OnlineRecognizerResult` 解耦：未来即便上游字段调整，对外只增不删本数据类的字段。
 *
 * @property text 当前累计的文本（partial 是流式增量、final 是一段话最终结果）
 * @property rawText decoder 原文；final 的 [text] 可能已经过 ITN/标点处理
 * @property confidence 整段平均置信度，[0.0, 1.0]；若引擎不支持恒为 1.0
 * @property tokens 与 [text] 对应的 token（subword）序列；BPE 模型下是 sentencepiece 子词
 * @property timestamps 每个 token 相对本 session 输入音频起点的时间（秒），跨句不归零；
 *   与 [tokens] 等长，引擎不支持时为空
 * @property tokenConfidences 每个 token 的逐 token 置信度，与 [tokens] 等长；引擎不支持时为空
 * @property speakerScore 目标说话人余弦相似度；仅在目标说话人开关开启且该段完成打分时非空，
 *   否则为 null（开关关闭 / 未注册目标 / 无 ASR 语音证据或 extractor 技术上无法产生 embedding）
 * @property isTargetSpeaker 该段是否判定为目标说话人；与 [speakerScore] 同步，未判定时为 null
 * @property isLast 该 final 是否由手动 stop/finish 产生，用于区分中间 endpoint final 与会话末尾 final
 * @property textNormalization ITN 来源范围：[AsrTextNormalization.text] 是加标点前的规整文本，
 *   来源偏移指向 [rawText]；未做 ITN 或无法明确映射时为 null（与鸿蒙 `AsrResult.textNormalization` 同义）
 */
public data class AsrResult(
    public val text: String,
    public val rawText: String = text,
    public val confidence: Float = 1.0f,
    public val tokens: List<String> = emptyList(),
    public val timestamps: List<Float> = emptyList(),
    public val tokenConfidences: List<Float> = emptyList(),
    public val speakerScore: Float? = null,
    public val isTargetSpeaker: Boolean? = null,
    public val isLast: Boolean = false,
    public val textNormalization: AsrTextNormalization? = null,
)

/** ITN 的一段来源范围：[rawText 的 sourceBegin, sourceEnd) 规整成 [text 的 textBegin, textEnd)，均为 UTF-16 偏移。 */
public data class AsrTextNormalizationSpan(
    public val sourceBegin: Int,
    public val sourceEnd: Int,
    public val textBegin: Int,
    public val textEnd: Int,
)

/** ITN 规整结果与逐段来源范围；改写单元整体不可再分，未改写的单元逐字对应。 */
public data class AsrTextNormalization(
    public val text: String,
    public val spans: List<AsrTextNormalizationSpan>,
)
