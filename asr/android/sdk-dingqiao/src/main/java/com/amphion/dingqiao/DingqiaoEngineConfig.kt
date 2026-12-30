package com.amphion.dingqiao

import com.amphion.asr.AsrConfig
import com.amphion.asr.AsrLanguage
import com.amphion.asr.EndpointRules
import com.amphion.asr.SessionConfig
import com.amphion.asr.SpeakerVadConfig
import com.amphion.asr.TargetSpeakerConfig
import com.amphion.asr.VadConfig
import com.amphion.police.PoliceEngineConfig
import java.io.File
import kotlin.math.roundToInt
import kotlin.math.roundToLong

internal object DingqiaoEngineConfig {

    /** 门控阈值设为 -1，保证始终走 onFinal 路径但仍计算 speakerScore。 */
    private const val SCORE_ONLY_THRESHOLD = -1.0f
    /**
     * 识别推理线程数。EC521S（MT6853）实测 2 线程与 4 线程的首字与句末时延相同，
     * 整机功耗低约 0.08 W（均已停止空转）。鸿蒙端默认仍为 4，见 RecognitionConfig.ets；
     * 此值只依据 Android 真机证据，不与鸿蒙对齐。
     */
    private const val DEFAULT_ASR_NUM_THREADS = 2
    private const val DEFAULT_VAD_END_MS = 800
    /** 缩短 Silero 起音确认窗（0.25s -> 0.15s），压低端侧人声开口到首包延迟约 100 ms。 */
    private const val DEFAULT_VAD_MIN_SPEECH_SEC = 0.15f
    private const val DEFAULT_ENDPOINT_MAX_UTTERANCE_MS = 20_000.0
    private const val MIN_VAD_END_MS = 500
    private const val MAX_VAD_END_MS = 10_000
    private const val MIN_VAD_BEGIN_MS = 500
    private const val MAX_VAD_BEGIN_MS = 10_000
    private const val MAX_AUDIO_DURATION_MS = 28_800_000L
    private const val DEFAULT_SPEAKER_VAD_THRESHOLD = 0.35f

    /**
     * 识别时声纹 extractor 的线程数。
     * 此前硬编码 8 线程，在 EC521S（MT6853，2×A76 + 6×A55，最高 2.0 GHz，3.6 GB RAM）上
     * 与 2 个 ASR 解码线程产生严重 barrier 争用与缓存抖动，拉高机主模式尾包时延。
     * 按设备最大 CPU 频点与核数自适应：低频低端机（max <= 2.2 GHz）用 2 线程，常规手机上限 4 线程。
     */
    private val SPEAKER_EXTRACTOR_THREADS: Int by lazy {
        resolveSpeakerExtractorThreads(
            cpuMaxFreqsKHz = readCpuMaxFreqsKHz(),
            availableProcessors = Runtime.getRuntime().availableProcessors(),
        )
    }

    internal fun resolveSpeakerExtractorThreads(
        cpuMaxFreqsKHz: List<Long>,
        availableProcessors: Int,
    ): Int {
        val peakFreqKHz = cpuMaxFreqsKHz.maxOrNull() ?: 0L
        return when {
            availableProcessors <= 2 -> 1
            peakFreqKHz in 1L..2_200_000L -> 2
            availableProcessors <= 4 -> 2
            else -> 4
        }
    }

    private fun readCpuMaxFreqsKHz(): List<Long> = runCatching {
        val cpuDir = File("/sys/devices/system/cpu")
        cpuDir.listFiles { f -> f.isDirectory && f.name.matches(Regex("cpu[0-9]+")) }
            ?.mapNotNull { dir ->
                File(dir, "cpufreq/cpuinfo_max_freq").takeIf { it.canRead() }
                    ?.readText()?.trim()?.toLongOrNull()
            }
            .orEmpty()
    }.getOrDefault(emptyList())
    private const val DEFAULT_SPEAKER_VAD_WINDOW_MS = 1500
    private const val DEFAULT_SPEAKER_VAD_HOP_MS = 500
    private const val LOW_POWER_SPEAKER_VAD_HOP_MS = 1000
    private const val DEFAULT_SPEAKER_VAD_CONSECUTIVE_BELOW = 2

    private val DEFAULT_ADAPTIVE_SPEAKER_VAD_HOP_MS: Int by lazy {
        resolveDefaultSpeakerVadHopMs(
            cpuMaxFreqsKHz = readCpuMaxFreqsKHz(),
            availableProcessors = Runtime.getRuntime().availableProcessors(),
        )
    }

    internal fun resolveDefaultSpeakerVadHopMs(
        cpuMaxFreqsKHz: List<Long>,
        availableProcessors: Int,
    ): Int {
        val peakFreqKHz = cpuMaxFreqsKHz.maxOrNull() ?: 0L
        return if (availableProcessors <= 2 || peakFreqKHz in 1L..2_200_000L) {
            LOW_POWER_SPEAKER_VAD_HOP_MS
        } else {
            DEFAULT_SPEAKER_VAD_HOP_MS
        }
    }

    fun mapLanguage(language: String): AsrLanguage = when (language.lowercase()) {
        "zh-cn", "zh-en", "zh_en" -> AsrLanguage.ZH_EN
        "zh-yue", "zh_yue" -> AsrLanguage.YUE_EN
        else -> throw IllegalArgumentException("unsupported language: $language")
    }

    fun buildAsrConfig(
        params: CreateEngineParams,
        speakerModelPath: String?,
        startParams: StartParams? = null,
    ): AsrConfig {
        require(params.online == DingqiaoOnlineMode.OFFLINE) {
            "only offline mode is supported"
        }
        val rule3Policy = rule3Policy(params, startParams)
        val userHotwords = sysGeneralLexicon(params)
        val hotwords = PoliceEngineConfig.effectiveHotwords(
            userHotwords = userHotwords,
            plateHotwords = true,
            stationHotwords = true,
            termsHotwords = true,
        )

        val builder = AsrConfig.Builder()
            .numThreads(DEFAULT_ASR_NUM_THREADS)
            .punctuation(true)
            .itn(true)
            .vad(true)
            .vadConfig(
                VadConfig(
                    minSpeechDurationSec = DEFAULT_VAD_MIN_SPEECH_SEC,
                    activeEndpointSilenceMs = vadEndMs(startParams),
                ),
            )
            .endpoint(true)
            .endpointRules(
                EndpointRules(
                    rule2MinTrailingSilenceSec = 2.0f,
                    rule3MinUtteranceLengthSec = rule3Policy.minUtteranceSec,
                ),
            )
            .disablePrepack(compatibleBoolean(params.extraParams["disablePrepack"], true))
        if (hotwords.isNotEmpty()) {
            builder.hotwords(hotwords, PoliceEngineConfig.HOTWORDS_SCORE_DEFAULT)
        }
        if (!speakerModelPath.isNullOrBlank() && File(speakerModelPath).isFile) {
            builder.targetSpeaker(
                TargetSpeakerConfig(
                    modelPath = speakerModelPath,
                    numThreads = SPEAKER_EXTRACTOR_THREADS,
                    threshold = SCORE_ONLY_THRESHOLD,
                    minSegSec = 0f,
                    preload = true,
                    enabledByDefault = false,
                    speakerVad = speakerVadConfig(startParams),
                ),
            )
        }
        return builder.build()
    }

    private val TONE_MARKED_PINYIN_TAIL = Regex(
        "^([\\u4e00-\\u9fff]+)\\s+([^\\u4e00-\\u9fff]*[āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜĀÁǍÀĒÉĚÈĪÍǏÌŌÓǑÒŪÚǓÙǕǗǙǛ][^\\u4e00-\\u9fff]*)$",
    )

    fun sysGeneralLexicon(params: CreateEngineParams): List<String> {
        return rawLexiconEntries(params.extraParams["sysGeneralLexicon"])
            .map(::sanitizeLexiconEntry)
            .filter(String::isNotEmpty)
    }

    internal fun sanitizeLexiconEntry(raw: String): String {
        val firstColumn = raw.substringBefore('\t').trim()
        if (firstColumn.isEmpty()) return ""
        val match = TONE_MARKED_PINYIN_TAIL.matchEntire(firstColumn)
        return match?.groupValues?.get(1) ?: firstColumn
    }

    private fun rawLexiconEntries(raw: Any?): List<String> = when (raw) {
        is List<*> -> raw.mapNotNull { it?.toString() }
        is String -> raw.split('\r', '\n', ',', '，')
        else -> emptyList()
    }

    /**
     * 会话级覆盖参数：vadEnd 与 speaker VAD 窗口都是运行时阈值，逐会话直接生效，不触发引擎重建。
     * speakerModelPath 为空时不下发 speakerVad（engine 未配置声纹能力）。
     */
    fun buildSessionConfig(
        startParams: StartParams,
        speakerModelPath: String?,
        voiceprintCapabilityProvisioned: Boolean = false,
    ): SessionConfig {
        val speakerVad = if (!speakerModelPath.isNullOrBlank()) {
            speakerVadConfig(startParams)
        } else {
            null
        }
        return SessionConfig(
            endpointSilenceMs = vadEndMs(startParams),
            initialSilenceTimeoutMs = vadBeginMs(startParams),
            initialSilenceConfirmationGraceMs = voiceprintConfirmationGraceMs(
                startParams,
                speakerModelPath,
                voiceprintCapabilityProvisioned,
            ),
            speakerVad = speakerVad,
            partialPreview = enablePartialPreview(startParams),
        )
    }

    private fun voiceprintConfirmationGraceMs(
        startParams: StartParams,
        speakerModelPath: String?,
        voiceprintCapabilityProvisioned: Boolean,
    ): Int? {
        val needsVoiceprintAudio = enableVoiceprintVerification(startParams) ||
            enableSpeakerVad(startParams) ||
            voiceprintCapabilityProvisioned
        if (!needsVoiceprintAudio || speakerModelPath.isNullOrBlank()) return null

        return (TargetSpeakerConfig(speakerModelPath).minSegSec * 1000).toInt()
    }

    fun vadBeginMs(startParams: StartParams): Int? {
        if (!startParams.extraParams.containsKey("vadBegin")) return null
        val value = finiteDouble(startParams.extraParams["vadBegin"]) ?: return null
        return value.coerceIn(MIN_VAD_BEGIN_MS.toDouble(), MAX_VAD_BEGIN_MS.toDouble()).roundToInt()
    }

    fun vadEndMs(startParams: StartParams?): Int {
        val raw = startParams?.extraParams?.get("vadEnd") ?: return DEFAULT_VAD_END_MS
        val value = finiteDouble(raw) ?: return DEFAULT_VAD_END_MS
        return value.coerceIn(MIN_VAD_END_MS.toDouble(), MAX_VAD_END_MS.toDouble()).roundToInt()
    }

    fun endpointMaxUtteranceSec(startParams: StartParams?): Float {
        val raw = startParams?.extraParams?.get("endpointMaxUtteranceMs")
        val durationMs = finiteDouble(raw)
            ?.takeIf { it > 0.0 }
            ?: DEFAULT_ENDPOINT_MAX_UTTERANCE_MS
        return (durationMs / 1000.0).toFloat().takeIf { it.isFinite() && it > 0f }
            ?: (DEFAULT_ENDPOINT_MAX_UTTERANCE_MS / 1000.0).toFloat()
    }

    data class Rule3Policy(
        val mode: String,
        val enabled: Boolean,
        val minUtteranceSec: Float,
    )

    fun rule3Policy(params: CreateEngineParams, startParams: StartParams?): Rule3Policy {
        val mode = (startParams?.extraParams?.get("recognizerMode")
            ?: params.extraParams["recognizerMode"])
            ?.toString()
            ?.trim()
            ?.lowercase()
            ?: if (startParams?.extraParams?.get("enableContinuousRecognition") == true) "long" else "short"
        require(mode == "short" || mode == "long") {
            "recognizerMode must be short or long"
        }
        return Rule3Policy(
            mode = mode,
            enabled = mode == "short",
            minUtteranceSec = if (mode == "short") endpointMaxUtteranceSec(startParams) else -1f,
        )
    }

    fun maxAudioDurationMs(startParams: StartParams): Long {
        if (startParams.extraParams["enableContinuousRecognition"] == true) return 0L
        val value = finiteDouble(startParams.extraParams["maxAudioDuration"]) ?: return 0L
        if (value <= 0.0) return 0L
        return value.coerceAtMost(MAX_AUDIO_DURATION_MS.toDouble()).roundToLong().coerceAtLeast(1L)
    }

    fun validateRecognitionMode(startParams: StartParams) {
        val raw = startParams.extraParams["recognitionMode"] ?: DingqiaoRecognitionMode.STREAM
        val mode = finiteDouble(raw)
        require(mode == DingqiaoRecognitionMode.STREAM.toDouble()) {
            "only recognitionMode=1 (external audio stream) is supported"
        }
    }

    fun isSupportedAudioFrameBytes(byteSize: Int): Boolean =
        byteSize == DINGQIAO_AUDIO_FRAME_BYTES

    fun enablePartialResult(startParams: StartParams): Boolean {
        val v = startParams.extraParams["enablePartialResult"]
        return when (v) {
            is Boolean -> v
            else -> true
        }
    }

    /**
     * 首字预览默认开启；调用方关闭中间结果时预览没有出口，一并不跑以省电。
     * 预览文本只作为 partial（isFinal=false）提前显示，正式结果到来后会被替换。
     */
    fun enablePartialPreview(startParams: StartParams): Boolean {
        if (!enablePartialResult(startParams)) return false
        return startParams.extraParams["enablePartialPreview"] as? Boolean ?: true
    }

    /** Police text normalization is enabled by default for delivery compatibility. */
    fun enablePoliceEnhancement(startParams: StartParams): Boolean {
        return startParams.extraParams["enablePoliceEnhancement"] as? Boolean ?: true
    }

    fun enableVoiceprintVerification(startParams: StartParams): Boolean {
        return startParams.extraParams["enableVoiceprintVerification"] == true
    }

    fun enableSpeakerVad(startParams: StartParams): Boolean {
        return startParams.extraParams["enableSpeakerVad"] as? Boolean ?: false
    }

    private fun speakerVadConfig(startParams: StartParams?): SpeakerVadConfig {
        return SpeakerVadConfig(
            threshold = startParams?.let { speakerVadThreshold(it) } ?: DEFAULT_SPEAKER_VAD_THRESHOLD,
            winSec = (startParams?.let { speakerVadWindowMs(it) } ?: DEFAULT_SPEAKER_VAD_WINDOW_MS) / 1000f,
            hopSec = (startParams?.let { speakerVadHopMs(it) } ?: DEFAULT_ADAPTIVE_SPEAKER_VAD_HOP_MS) / 1000f,
            consecutiveBelow = startParams?.let { speakerVadConsecutiveBelow(it) }
                ?: DEFAULT_SPEAKER_VAD_CONSECUTIVE_BELOW,
            enabledByDefault = false,
        )
    }

    private fun speakerVadThreshold(startParams: StartParams): Float {
        return asFloat(startParams.extraParams["speakerVadThreshold"], DEFAULT_SPEAKER_VAD_THRESHOLD)
            .coerceIn(-1.0f, 1.0f)
    }

    private fun speakerVadWindowMs(startParams: StartParams): Int {
        return asInt(startParams.extraParams["speakerVadWindowMs"], DEFAULT_SPEAKER_VAD_WINDOW_MS)
            .coerceIn(500, 5000)
    }

    private fun speakerVadHopMs(startParams: StartParams): Int {
        return asInt(startParams.extraParams["speakerVadHopMs"], DEFAULT_ADAPTIVE_SPEAKER_VAD_HOP_MS)
            .coerceIn(100, 2000)
    }

    private fun speakerVadConsecutiveBelow(startParams: StartParams): Int {
        return asInt(
            startParams.extraParams["speakerVadConsecutiveBelow"],
            DEFAULT_SPEAKER_VAD_CONSECUTIVE_BELOW,
        ).coerceIn(1, 5)
    }

    fun voiceprintIds(startParams: StartParams): List<String> {
        return stringList(startParams.extraParams["voiceprintIds"])
    }

    private fun stringList(raw: Any?): List<String> = when (raw) {
        is List<*> -> raw.mapNotNull { it?.toString()?.trim()?.takeIf(String::isNotEmpty) }
        is String -> raw.split('\n', ',', '，').map(String::trim).filter(String::isNotEmpty)
        else -> emptyList()
    }

    /** Mirrors Harmony's tolerant host-parameter policy without changing strict capability flags. */
    private fun compatibleBoolean(raw: Any?, defaultValue: Boolean): Boolean = when (raw) {
        is Boolean -> raw
        is Number -> raw.toDouble().takeIf { it.isFinite() }?.let { it != 0.0 } ?: defaultValue
        is String -> raw.trim().equals("true", ignoreCase = true) || raw.trim() == "1"
        else -> defaultValue
    }

    private fun asInt(raw: Any?, defaultValue: Int): Int =
        finiteDouble(raw)?.roundToInt() ?: defaultValue

    private fun asFloat(raw: Any?, defaultValue: Float): Float =
        finiteDouble(raw)?.toFloat() ?: defaultValue

    private fun finiteDouble(raw: Any?): Double? = when (raw) {
        is Number -> raw.toDouble().takeIf { it.isFinite() }
        is String -> raw.toDoubleOrNull()?.takeIf { it.isFinite() }
        else -> null
    }
}
