package com.amphion.asr.internal

import android.os.Handler
import android.os.HandlerThread
import com.amphion.asr.AsrCallback
import com.amphion.asr.AsrError
import com.amphion.asr.AsrErrorCode
import com.amphion.asr.AsrResult
import com.amphion.asr.SessionConfig
import com.amphion.asr.SpeakerVadConfig
import com.k2fsa.sherpa.onnx.OnlineRecognizer
import com.k2fsa.sherpa.onnx.OnlineRecognizerResult
import com.k2fsa.sherpa.onnx.OnlineStream
import com.k2fsa.sherpa.onnx.Vad
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.max

/**
 * 单次识别会话：一条 native [OnlineStream] + 三条专用线程。
 *
 * 线程：
 * - decoder thread "asr-decode-<id>"：串行 acceptWaveform + decode + getResult
 * - postprocess thread "asr-postprocess-<id>"：ASR final 出来之后串行做 ITN -> 标点
 *   （由 [PostProcessor] 自管）
 * - callback thread "asr-callback-<id>"：串行 dispatch 业务 callback
 *
 * 业务录音线程 -> SDK decoder -> SDK postprocess -> SDK callback -> 业务主线程，
 * 整条单链上不会出现"先收到原文 final，然后再被异步替换"的 UI 抖动。
 *
 * 指标采集：[MetricsCollector] 在关键时序点累积；onFinal 同帧构造 [com.amphion.asr.AmphionMetrics]
 * 同时打 logcat + 经回调线程 dispatch；session close 再打一份 SESSION 维度。
 */
internal class SessionImpl(
    private val engineImpl: EngineImpl,
    private val recognizer: OnlineRecognizer,
    private val vad: Vad?,
    private val sampleRate: Int,
    private val callback: AsrCallback,
    private val sessionId: Int,
    private val startupBundle: EngineStartupBundle?,
    private val sessionConfig: SessionConfig? = null,
) {

    private val closed = AtomicBoolean(false)
    private val stopped = AtomicBoolean(false)
    private val decoderSubmissionFence = DecoderSubmissionFence()
    private val pcmSubmissionLimiter = PcmSubmissionLimiter(sampleRate * PCM_PENDING_SECONDS)

    private val decoderThread = HandlerThread("asr-decode-$sessionId").apply { start() }
    private val decoderHandler = Handler(decoderThread.looper)

    /** 首字预览；未启用 VAD 或会话关闭预览时为 null。见 [PartialPreview]。 */
    private val partialPreview: PartialPreview? =
        if (vad != null && sessionConfig?.partialPreview != false) {
            PartialPreview(recognizer, sampleRate, sessionId) { token, text ->
                decoderHandler.post { publishPreview(token, text) }
            }
        } else {
            null
        }

    /**
     * 后台 ASR 线程：句间硬重启的预热流（[RestartStreamPrewarmer]）与换人切分的前缀预解码
     * （[SpeakerPrefixPredecoder]）共用，同一时刻至多一路后台解码。
     */
    private val asrBackgroundThread = HandlerThread("asr-bg-$sessionId").apply { start() }
    private val asrBackgroundHandler = Handler(asrBackgroundThread.looper)
    private val restartPrewarmer: RestartStreamPrewarmer<OnlineStream>? =
        if (RESTART_STREAM_WARMUP_DURATION_MS > 0) {
            RestartStreamPrewarmer(
                post = { task -> asrBackgroundHandler.post(task) },
                build = ::buildPrewarmedStream,
                release = { s -> NativeGuard.runQuietly("prewarmStream.release") { s.release() } },
            )
        } else {
            null
        }
    private val prefixPredecoder = SpeakerPrefixPredecoder<OnlineStream>(
        post = { task -> asrBackgroundHandler.post(task) },
        decode = ::predecodeSpeakerPrefix,
        extendDecode = ::extendSpeakerPrefixPredecode,
        release = { s -> NativeGuard.runQuietly("prefixPredecode.release") { s.release() } },
    )

    private val callbackThread = HandlerThread("asr-callback-$sessionId").apply { start() }
    private val callbackHandler = Handler(callbackThread.looper)
    private val finalCallbackOrderGate = FinalCallbackOrderGate()

    @Volatile
    private var stream: OnlineStream

    @Volatile
    private var lastPartialText: String = ""

    @Volatile
    private var currentHotwords: String = engineImpl.engineHotwords

    // -------- 目标说话人门控（形态A 输出门控）状态 --------

    /** 运行时开关；与 updateHotwords 同源可随时切换。decoder 线程读、业务线程写，故 @Volatile。 */
    @Volatile
    private var targetSpeakerEnabled: Boolean =
        engineImpl.targetSpeakerConfig?.enabledByDefault ?: false

    /** 目标说话人 VAD 开关：目标人离场时提前 endpoint。 */
    @Volatile
    private var speakerVadEnabled: Boolean =
        (sessionConfig?.speakerVad ?: engineImpl.targetSpeakerConfig?.speakerVad)
            ?.enabledByDefault ?: false

    /** 已注册目标向量（已 L2 归一）；null = 未注册。 */
    @Volatile
    private var targetEmbedding: FloatArray? = null

    /** 注册样本的独立模板（缺陷 #97）：多模板时打分取最大，避免合并质心稀释判别力。 */
    private var targetTemplates: List<FloatArray> = emptyList()
    /** final 打分专用的多尺度模板（整文件 + 2 s 分段）；为空时 final 退回 [targetTemplates]。 */
    private var targetFinalTemplates: List<FloatArray> = emptyList()

    /** 声纹打分器；decoder 线程独占，首次开关开启时懒加载。 */
    private var speakerVerifier: SpeakerVerifier? = null

    /**
     * 会话内声纹提取串行锁：decoder 线程打分与投机刷新（后台单线程）共用，
     * 保证任何时刻最多一路 ONNX 在算 embedding（缺陷 #98：两路 8 线程争抢引发 5x 尖峰）。
     */
    private val speakerScoreLock = Any()

    /**
     * 语音进行中的投机 final 打分组件：把端点同步现算的滑窗 embedding 提前算好缓存，
     * 端点 [prepareFinal] 按窗内容校验命中消费，未命中按原路径现算。分数语义零变化。
     */
    private var speakerSpeculator: SpeakerFinalScoreSpeculator? = null

    /** 生效的 speaker VAD 配置：优先会话级 [sessionConfig] 覆盖，否则回落 engine 级。 */
    private val effectiveSpeakerVad: SpeakerVadConfig?
        get() = sessionConfig?.speakerVad ?: engineImpl.targetSpeakerConfig?.speakerVad

    private val speakerPcmBuffers = SpeakerPcmBuffers(UTT_MAX_SAMPLES)
    private val effectiveSpeechBuffer = EffectiveSpeechBuffer(sampleRate, UTT_MAX_SAMPLES)
    private val recognizerResetGeneration = RecognizerResetGeneration()
    private val speechBoundarySignals = SpeechBoundarySignalTracker()
    private val agcIngress = StreamingAgcIngress(StreamingAgcProcessor(sampleRate), ::guardAgcFrames)

    private val stablePrefixIntervalSamples: Long = if (
        engineImpl.endpointRules.rule3MinUtteranceLengthSec < 0f
    ) LONG_FORM_STABLE_PREFIX_INTERVAL_SEC * sampleRate else 0L
    private var publicSamplesFed: Long = 0L
    // Native token times restart with each stream; public results use the session PCM clock.
    private var streamStartSample: Long = 0L
    private var stablePrefixSamples: Long = 0L
    private var nextStablePrefixCheckSamples: Long = stablePrefixIntervalSamples

    /** speaker vad 打分终点按 native segment 的绝对 sample 位置推进，不依赖调用方 PCM 分块。 */
    private var svScoreScheduler: SpeakerVadScoreScheduler? = null

    /** speaker vad 状态：当前 speech 段内是否已经确认目标人出现。 */
    private var svTargetConfirmed = false
    /** 本句里达到门限的窗里的最高分，见 [speakerStreamingConfirmCounts]（缺陷 #87）。 */
    private var svBestTargetScore: Float? = null

    /** speaker vad 状态：目标人确认后，连续低于阈值的窗口数量。 */
    private var svBelowCount = 0

    /** speaker vad 状态：当前 utterance 是否已被判为连续非目标，应在 final 阶段拒绝。 */
    private var svRejectCurrentUtterance = false

    /** speaker vad 状态：最近一次窗口相似度，供 rejected final 携带分数。 */
    private var svLastScore: Float? = null

    /** Bounded PCM + score ledger that splits a target -> other turn (Harmony parity). */
    private var svTurnFinalizer: SpeakerTurnFinalizer? = null
    private var svPendingSplit: SpeakerTurnSplit? = null

    /** A replayed non-target suffix stays rejected until a window reconfirms the target. */
    private var svAwaitingTargetAfterDeparture = false
    /** 本会话是否已发布过机主 final：到达侧切分只在"机主 → 非机主 → 机主"的回归场景启用（缺陷 #102）。 */
    private var svTargetPublishedInSession = false
    /** 上一句是否以 Speaker VAD 拒识收尾；用于判断新流 t=0 起连续语音是否属于被截断的他人尾音。 */
    private var svPrecededByRejectedUtterance = false
    /** 自上一次声纹打分以来，VAD 是否在本跳窗口内看到过语音；静音窗口的低分不构成离场。 */
    private var svHopSpeechSeen = false
    private var svContextWaitStartedSample = -1

    /** publicSamplesFed when the speaker-turn buffer last restarted; maps stream timestamps onto it. */
    private var svTurnBufferStartSample: Long = 0L

    private val metrics = MetricsCollector(
        sessionId = sessionId,
        language = engineImpl.asrLanguage,
    )

    @Volatile
    private var startupBundlePending: EngineStartupBundle? = startupBundle

    // -------- VAD pipeline 状态（仅当 [vad] 非空且 [activeEpSilenceMs] > 0 时使用） --------

    /** silero VAD 的窗口大小，必须按窗口对齐喂入；当前 SDK 只用 silero。 */
    private val vadWindowSize: Int = VAD_WINDOW_SIZE

    /** VAD 检测到 speech 后多少毫秒静音就主动 endpoint；0 = 禁用主动 endpoint，只做 onset 日志。 */
    private val activeEpSilenceMs: Int =
        sessionConfig?.endpointSilenceMs ?: engineImpl.vadConfig.activeEndpointSilenceMs

    /** 首次起音前允许处理的真实 PCM 时长；0 = 禁用。 */
    private val initialSilenceTimeoutSamples: Long =
        ((sessionConfig?.initialSilenceTimeoutMs ?: 0).toLong() * sampleRate / 1000L)

    /** 声纹等慢证据场景的一次性确认窗口；没有声纹能力时忽略，并钳制到声纹最短片段。 */
    private val initialSilenceConfirmationGraceSamples: Long = run {
        val requestedMs = (sessionConfig?.initialSilenceConfirmationGraceMs ?: 0).toLong()
        val maxMs = engineImpl.targetSpeakerConfig
            ?.let { (it.minSegSec * 1000).toLong().coerceAtLeast(0L) }
            ?: 0L
        minOf(requestedMs, maxMs) * sampleRate / 1000L
    }

    /** 首次 speech onset 前已经送入 VAD 的完整窗口样本数。 */
    private var initialSilenceSamples: Long = 0L

    /** 当前超时判定边界；只有阈值附近存在连续声学活动时才会扩展一次。 */
    private var initialSilenceDeadlineSamples: Long = initialSilenceTimeoutSamples

    private var initialSilenceGraceGranted: Boolean = false

    /** 一旦检测到过 speech，本会话不再触发首段静音超时。 */
    private var initialSpeechDetected: Boolean = false

    /** 防止超时回调和后续排队音频重复触发生命周期结束。 */
    @Volatile
    private var initialSilenceTimeoutSent: Boolean = false

    /** 声能只触发有界确认，不会直接或永久标记 speech。 */
    private val initialAcousticActivity = if (
        initialSilenceTimeoutSamples > 0L && initialSilenceConfirmationGraceSamples > 0L
    ) InitialAcousticActivityTracker(sampleRate) else null

    /** 当前是否处于 speech 段内（VAD onset 后 → 主动 endpoint / hard restart 之间）。 */
    @Volatile
    private var vadSpeechActive: Boolean = false

    /** speech 段后已累计的尾部静音毫秒数。 */
    @Volatile
    private var trailingSilenceMs: Int = 0
    private var vadEndpointRecheckSample: Long = 0

    /** 不足 [vadWindowSize] 的余数 PCM；下次 feed 时拼回；只在 decoder 线程访问。 */
    private var vadCarry: FloatArray = FloatArray(0)

    /**
     * 静音段不送 encoder 的门控；没有 VAD 就没有门控。只在 decoder 线程访问。
     * 能否进入 IDLE 还要看 [encoderIdleAllowed]（目标说话人 / speaker VAD / 首段静音计时期间不门控）。
     */
    private val encoderIdleGate: EncoderIdleGate? =
        if (vad != null && ENCODER_IDLE_PREROLL_MS > 0) EncoderIdleGate(sampleRate, ENCODER_IDLE_PREROLL_MS) else null

    /** 进入 IDLE 时 stream 自上次 reset 起已收下的样本数；恢复时据此把时间轴原点对回去。 */
    private var idleStreamSamplesBeforeGap: Long = 0L

    /** IDLE 期间的能量兜底：silero 迟报起音时由它唤醒，见 [IdleEnergyProbe]。 */
    private val idleEnergyProbe: IdleEnergyProbe? = if (encoderIdleGate != null) IdleEnergyProbe(sampleRate) else null
    private var vadProcessedSamples: Long = 0
    private var vadLastSpeechEndSample: Long = -1

    private val postProcessor: PostProcessor =
        PostProcessor(
            sessionId = sessionId,
            itn = engineImpl.sharedItn,
            punctuation = engineImpl.sharedPunctuation,
            onProcessed = { processed, postProcessMs -> dispatchFinal(processed, postProcessMs) },
            onError = { err -> postError(err) },
        )

    init {
        // 解码线程在首块解码时由 native 绑到快核（AsrCpuPlacement）；回调线程（鼎桥警务增强在此同步执行）
        // 与后处理线程（标点/ITN）也绑上。息屏时只绑解码线程会让下游留在被限频的小核上，收尾反而更慢。
        callbackHandler.post { runCatching { recognizer.pinCurrentThread() } }
        postProcessor.afterPendingFinals { runCatching { recognizer.pinCurrentThread() } }
    }

    init {
        stream = when (val r = NativeGuard.run("recognizer.createStream") {
            recognizer.createStream(hotwords = currentHotwords)
        }) {
            is NativeResult.Ok -> r.value
            is NativeResult.Err -> {
                quitThreadsQuietly()
                throw IllegalStateException("Failed to create stream: ${r.error.message}", r.error.cause)
            }
        }
        // 把每个 session 实际生效的热词打出来；空字符串说明这个 session 不带热词
        // （sherpa-onnx native 端会跟 recognizer 自己 init 时 encoded 的 hotwords_ 合并）
        val activeWordsPreview = if (currentHotwords.isEmpty()) {
            "<none>"
        } else {
            currentHotwords.split('\n').filter { it.isNotBlank() }.let { all ->
                "${all.size} word(s): ${all.take(5).joinToString(" / ")}" +
                    if (all.size > 5) " /..." else ""
            }
        }
        Logger.i(
            "Session #$sessionId stream created: hotwords=$activeWordsPreview " +
                "(engine score=${engineImpl.engineHotwordsScore})",
        )
        callbackHandler.post {
            safeCallback { callback.onSessionStarted() }
        }
        // 与 Harmony zhen 配置对齐：首次 stream 不做合成静音预热。ORT Session 已在 engine
        // 创建阶段完成，直接接收调用方真实 PCM，避免 session ready 后再排入额外 decode 工作。
        if (INITIAL_STREAM_WARMUP_DURATION_MS > 0) {
            decoderHandler.post { warmUpEncoder(INITIAL_STREAM_WARMUP_DURATION_MS) }
        }
    }

    val isClosed: Boolean
        get() = closed.get()

    // -------- public 方法（被 AsrSession 转发） --------

    fun acceptPcmFloat(samples: FloatArray) {
        var offset = 0
        while (offset < samples.size) {
            val end = minOf(offset + PCM_SUBMISSION_CHUNK_SAMPLES, samples.size)
            if (!submitPcmChunk(samples, offset, end)) return
            offset = end
        }
    }

    fun acceptPcmShort(samples: ShortArray) {
        if (closed.get() || stopped.get()) return
        var offset = 0
        while (offset < samples.size) {
            val end = minOf(offset + PCM_SUBMISSION_CHUNK_SAMPLES, samples.size)
            val floats = FloatArray(end - offset)
            var i = offset
            while (i < end) {
                floats[i - offset] = samples[i] / 32768f
                i++
            }
            if (!submitPcmChunk(floats, 0, floats.size)) return
            offset = end
        }
    }

    private fun submitPcmChunk(samples: FloatArray, fromIndex: Int, toIndex: Int): Boolean {
        val sampleCount = toIndex - fromIndex
        if (sampleCount <= 0 || !pcmSubmissionLimiter.reserve(sampleCount)) return false

        var scheduled = false
        val accepted = try {
            decoderSubmissionFence.submitActive {
                val copy = samples.copyOfRange(fromIndex, toIndex)
                scheduled = decoderHandler.post {
                    try {
                        agcIngress.accept(copy, ::feedAndDecode)
                    } finally {
                        pcmSubmissionLimiter.release(copy.size)
                    }
                }
                if (scheduled) {
                    // 16-bit PCM 单声道：每个 sample 2 字节
                    metrics.onPcmAccepted(sampleCount * 2)
                }
            }
        } finally {
            if (!scheduled) pcmSubmissionLimiter.release(sampleCount)
        }
        if (!accepted) {
            Logger.d("acceptPcm dropped (closed=${closed.get()}, stopped=${stopped.get()})")
        }
        return accepted && scheduled
    }

    fun updateHotwords(words: List<String>, score: Float) {
        if (closed.get()) {
            Logger.w("updateHotwords ignored: session closed")
            return
        }
        if (score != engineImpl.engineHotwordsScore) {
            Logger.w(
                "updateHotwords: requested score=$score differs from engine-level " +
                    "score=${engineImpl.engineHotwordsScore}; only the latter is honored. " +
                    "Recreate AsrEngine to truly change score.",
            )
        }
        val newHotwords = HotwordEncoderNormalizer.normalizeJoined(words, engineImpl.asrLanguage)
        if (newHotwords == currentHotwords) {
            Logger.d("updateHotwords: identical, no-op")
            return
        }
        val submitted = decoderSubmissionFence.submitActive {
            decoderHandler.post {
                if (!agcIngress.flush("agc.flush(updateHotwords)", ::feedAndDecode)) {
                    return@post
                }
                val r = NativeGuard.run("recognizer.createStream(updateHotwords)") {
                    recognizer.createStream(hotwords = newHotwords)
                }
                when (r) {
                    is NativeResult.Ok -> {
                        val old = stream
                        stream = r.value
                        streamStartSample = publicSamplesFed
                        // The new stream must not inherit PCM or timing from the replaced stream.
                        encoderIdleGate?.reset()
                        idleEnergyProbe?.disarm()
                        idleStreamSamplesBeforeGap = 0L
                        currentHotwords = newHotwords
                        lastPartialText = ""
                        NativeGuard.runQuietly("oldStream.release") { old.release() }
                        // 与 hardRestart 同源逻辑：stream 切换后 VAD 状态也要回到初始
                        NativeGuard.runQuietly("vad.reset(updateHotwords)") { vad?.reset() }
                        vadProcessedSamples = 0
                        vadLastSpeechEndSample = -1
                        vadSpeechActive = false
                        trailingSilenceMs = 0
                        vadCarry = FloatArray(0)
                        resetSpeakerVadState()
                        speakerPcmBuffers.clearAll()
                        effectiveSpeechBuffer.reset()
                        Logger.i("updateHotwords applied: ${words.size} words")
                    }
                    is NativeResult.Err -> {
                        Logger.w("updateHotwords failed, keep old stream: ${r.error.message}")
                        postError(r.error)
                    }
                }
            }
        }
        if (!submitted) Logger.w("updateHotwords ignored: session stopped")
    }

    // -------- 目标说话人门控 public 方法（被 AsrSession 转发） --------

    fun setTargetSpeaker(embedding: FloatArray) {
        if (closed.get()) return
        targetEmbedding = embedding.copyOf()
        targetTemplates = emptyList()
        targetFinalTemplates = emptyList()
        Logger.i("session $sessionId target speaker embedding set: dim=${embedding.size}")
    }

    /** 注入注册样本的多模板；打分对这些模板取最大相似度（与鸿蒙同口径）。 */
    fun setTargetSpeakerTemplates(templates: List<FloatArray>) {
        if (closed.get() || templates.isEmpty()) return
        targetTemplates = templates.map { it.copyOf() }
        Logger.i("session $sessionId target speaker templates set: count=${templates.size}")
    }

    /**
     * final 打分专用的多尺度模板（整文件 + 2 s 分段）。客户「OKOK」有效语音不到 1 s，对 8 s 整文件
     * 模板只有 0.37（刚过 0.35）；同尺度的分段模板把它抬到 0.44。只影响 final：流式确认、离场检测
     * 与收尾切片继续用 [targetTemplates]，非机主被"确认"的门槛不变（与鸿蒙 setTargetSpeakerFinalTemplates 同口径）。
     */
    fun setTargetSpeakerFinalTemplates(templates: List<FloatArray>) {
        if (closed.get()) return
        targetFinalTemplates = templates.map { it.copyOf() }
        Logger.i("session $sessionId target speaker final templates set: count=${templates.size}")
    }

    fun clearTargetSpeaker() {
        targetEmbedding = null
        targetFinalTemplates = emptyList()
        Logger.i("session $sessionId target speaker embedding cleared")
    }

    fun setTargetSpeakerEnabled(enabled: Boolean) {
        if (closed.get()) {
            Logger.w("setTargetSpeakerEnabled ignored: session closed")
            return
        }
        if (engineImpl.targetSpeakerConfig == null) {
            Logger.w(
                "setTargetSpeakerEnabled($enabled) ignored: AsrConfig.targetSpeaker not configured",
            )
            return
        }
        targetSpeakerEnabled = enabled
        // 懒加载 verifier 放到 decoder 线程：既不阻塞业务线程，又与段末打分共线程保证可见性。
        if (enabled) decoderHandler.post { ensureVerifier() }
    }

    fun setSpeakerVadEnabled(enabled: Boolean) {
        if (closed.get()) {
            Logger.w("setSpeakerVadEnabled ignored: session closed")
            return
        }
        val speakerVad = effectiveSpeakerVad
        if (speakerVad == null) {
            Logger.w(
                "setSpeakerVadEnabled($enabled) ignored: TargetSpeakerConfig.speakerVad not configured",
            )
            return
        }
        speakerVadEnabled = enabled
        decoderHandler.post {
            resetSpeakerVadState()
            if (enabled) ensureVerifier()
        }
    }

    fun stop() {
        pcmSubmissionLimiter.stopAccepting()
        decoderSubmissionFence.submitStop {
            stopped.set(true)
            decoderHandler.post {
                partialPreview?.stop()
                val agcOk = agcIngress.flush("agc.flush(stop)", ::feedAndDecode)
                if (agcOk && resumeEncoderFromIdle("stop")) {
                    maybeCommitFinishDeparture()
                    val r = NativeGuard.run("stream.inputFinished+drain") {
                        if (speakerVadEnabled) {
                            flushAdaptiveFinalTail(
                                scope = "speaker-terminal",
                                minimumPaddingMs = SPEAKER_FINAL_TAIL_MIN_PADDING_MS,
                            )
                        } else {
                            flushAdaptiveFinalTail()
                        }
                        stream.inputFinished()
                        drainDecoder(isFinal = true, restartAfterFinal = false, isLastFinal = true)
                    }
                    if (r is NativeResult.Err) {
                        postError(r.error)
                    }
                }
                // VAD 状态与 stream 同步：用户手动 stop 等价于一段语音结束
                NativeGuard.runQuietly("vad.reset(stop)") { vad?.reset() }
                vadProcessedSamples = 0
                vadLastSpeechEndSample = -1
                vadSpeechActive = false
                trailingSilenceMs = 0
                vadCarry = FloatArray(0)
                speechBoundarySignals.reset()
                svAwaitingTargetAfterDeparture = false
                resetSpeakerVadState()
                speakerPcmBuffers.clearAll()
                effectiveSpeechBuffer.reset()
                agcIngress.close()
                logEncoderIdleSummary()
                if (finalCallbackOrderGate.requestStopped()) postSessionStopped()
            }
        }
    }

    fun close() {
        pcmSubmissionLimiter.stopAccepting()
        val closing = decoderSubmissionFence.submitClose {
            closed.set(true)
            partialPreview?.close()
            restartPrewarmer?.close()
            decoderHandler.removeCallbacksAndMessages(null)
            decoderHandler.post {
                prefixPredecoder.discard()
                asrBackgroundThread.quitSafely()
                NativeGuard.runQuietly("stream.release") { stream.release() }
                // VAD 是 per-engine 共享的，session 关闭只 reset（清内部 buffer），不 release
                NativeGuard.runQuietly("vad.reset(close)") { vad?.reset() }
                resetSpeakerVadState()
                speakerPcmBuffers.clearAll()
                effectiveSpeechBuffer.reset()
                agcIngress.close()
                decoderThread.quitSafely()
            }
        }
        if (!closing) return
        engineImpl.unregister(this)

        try { postProcessor.close() } catch (_: Throwable) {}
        speakerSpeculator?.close()
        speakerSpeculator = null

        // 派发 SESSION 维度指标（在 callback 线程上执行）
        val sessionMetrics = metrics.snapshotSession()
        metrics.emit(sessionMetrics, callback, callbackHandler)

        callbackHandler.removeCallbacksAndMessages(null)
        callbackHandler.post {
            callbackThread.quitSafely()
        }
        Logger.d("session $sessionId closed")
    }

    /** Native AGC failures become SDK errors instead of terminating the decoder Looper. */
    private inline fun guardAgcFrames(
        operation: String,
        action: () -> List<ProcessedAudioFrame>,
    ): List<ProcessedAudioFrame>? {
        return when (val result = NativeGuard.run(operation, action)) {
            is NativeResult.Ok -> result.value
            is NativeResult.Err -> {
                postError(result.error)
                null
            }
        }
    }

    /**
     * 同步等待 decoder thread 真正退出。
     *
     * [EngineImpl.close] 在释放 per-engine vad 之前调用本方法，确保 decoder 线程上
     * 没有「正在执行的 feedAndDecode」还会去碰 vad 的 native pointer——否则会出现
     * SIGSEGV 0x0 in `Vad.isSpeechDetected`（参见 0.2.2 之前的崩溃 backtrace）。
     *
     * 时序保证：
     * 1. close() 已经 post 了 stream.release + vad.reset + decoderThread.quitSafely() 任务
     * 2. quitSafely 让 looper 处理完当前队列里所有消息后退出，从而保证 feedAndDecode 当前
     *    那一次循环跑完才让 vad 进入「随时可被 release」状态
     * 3. Thread.join(timeout) 等到 thread 真正退出（状态 TERMINATED）才返回
     *
     * @param timeoutMs 最长等待毫秒数；超时返回 false（病态 hang 时不无限阻塞 close 流程）
     */
    internal fun awaitDecoderQuit(timeoutMs: Long): Boolean {
        return try {
            val deadline = System.nanoTime() + timeoutMs * 1_000_000L
            decoderThread.join(timeoutMs)
            // 预览线程也会调用 recognizer：engine 释放 native 前必须同样等它退出。
            val previewLeftMs = ((deadline - System.nanoTime()) / 1_000_000L).coerceAtLeast(1L)
            val previewQuit = partialPreview?.awaitQuit(previewLeftMs) ?: true
            // 后台 ASR 线程（预热流 / 前缀预解码）同样会调用 recognizer。
            val backgroundLeftMs = ((deadline - System.nanoTime()) / 1_000_000L).coerceAtLeast(1L)
            asrBackgroundThread.join(backgroundLeftMs)
            !decoderThread.isAlive && previewQuit && !asrBackgroundThread.isAlive
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
    }

    // -------- decoder loop --------

    private fun warmUpEncoder(durationMs: Int) {
        if (closed.get()) return
        val n = (sampleRate.toLong() * durationMs / 1000L).toInt().coerceAtLeast(0)
        if (n == 0) return
        val r = NativeGuard.run("warmUpEncoder") { warmUpStream(stream, n) }
        when (r) {
            is NativeResult.Ok -> {
                lastPartialText = ""
                Logger.i("session $sessionId encoder warm-up done: ${durationMs}ms silence, $n samples")
            }
            is NativeResult.Err -> Logger.w("session $sessionId encoder warm-up failed: ${r.error.message}")
        }
    }

    /**
     * 预热一条新流：喂 [silenceSamples] 个静音样本并解完，再 reset（只清解码假设，保留 encoder 缓存）。
     * 同步预热与后台预热（[buildPrewarmedStream]）共用，保证两条路径对流做的操作完全相同。
     */
    private fun warmUpStream(target: OnlineStream, silenceSamples: Int) {
        target.acceptWaveform(FloatArray(silenceSamples), sampleRate)
        while (recognizer.isReady(target)) {
            recognizer.decode(target)
        }
        recognizer.reset(target)
    }

    /**
     * decoder 线程：按安全前缀（最后一次确认机主的窗口之前）启动前缀预解码；本句已有预解码（机主掉分后又回来，
     * 之后再掉分）时只把变长的那一段补喂进去。
     */
    private fun startSpeakerPrefixPredecode(finalizer: SpeakerTurnFinalizer) {
        if (!PREFIX_PREDECODE_ENABLED || engineImpl.sharesBigCoresWithVoiceprint || closed.get()) return
        val safeEnd = finalizer.safePrefixEndSample()
        if (safeEnd <= 0) return
        val processed = finalizer.processedSamples()
        if (safeEnd > processed.size) return
        if (prefixPredecoder.isActive()) {
            if (safeEnd <= prefixPredecoder.coveredSamples()) return
            if (prefixPredecoder.extend(svTurnBufferStartSample, processed.copyOfRange(0, safeEnd), currentHotwords)) {
                Logger.metric("kind=SPEAKER_TURN sessionId=$sessionId decision=prefix-predecode-extend samples=$safeEnd")
            }
            return
        }
        prefixPredecoder.start(svTurnBufferStartSample, processed.copyOfRange(0, safeEnd), currentHotwords)
        Logger.metric("kind=SPEAKER_TURN sessionId=$sessionId decision=prefix-predecode-start samples=$safeEnd")
    }

    /** 后台线程：新流喂入前缀并解完所有就绪块（不补尾、不 inputFinished）；中途关闭则作废。 */
    private fun predecodeSpeakerPrefix(
        prefix: FloatArray,
        hotwords: String,
    ): SpeakerPrefixPredecoder.Prepared<OnlineStream>? {
        if (closed.get()) return null
        val created = when (val r = NativeGuard.run("prefixPredecode.createStream") {
            recognizer.createStream(hotwords = hotwords)
        }) {
            is NativeResult.Ok -> r.value
            is NativeResult.Err -> return null
        }
        val decoded = NativeGuard.run("prefixPredecode.decode") {
            created.acceptWaveform(prefix, sampleRate)
            var decodes = 0
            while (!closed.get() && recognizer.isReady(created)) {
                recognizer.decode(created)
                decodes++
            }
            if (closed.get()) -1 else decodes
        }
        val decodes = (decoded as? NativeResult.Ok)?.value ?: -1
        if (decodes < 0) {
            NativeGuard.runQuietly("prefixPredecode.release") { created.release() }
            return null
        }
        return SpeakerPrefixPredecoder.Prepared(created, decodes)
    }

    /** 后台线程：把安全前缀新增的一段补喂进预解码流并解完就绪块；返回本次解码次数，失败或会话已关闭时为 null。 */
    private fun extendSpeakerPrefixPredecode(stream: OnlineStream, samples: FloatArray): Int? {
        if (closed.get()) return null
        val decoded = NativeGuard.run("prefixPredecode.extend") {
            stream.acceptWaveform(samples, sampleRate)
            var decodes = 0
            while (!closed.get() && recognizer.isReady(stream)) {
                recognizer.decode(stream)
                decodes++
            }
            if (closed.get()) -1 else decodes
        }
        return (decoded as? NativeResult.Ok)?.value?.takeIf { it >= 0 }
    }

    /** 在预热线程上新建一条流并按硬重启的时长预热；失败或会话已关闭时返回 null。 */
    private fun buildPrewarmedStream(hotwords: String): OnlineStream? {
        if (closed.get()) return null
        val n = (sampleRate.toLong() * RESTART_STREAM_WARMUP_DURATION_MS / 1000L).toInt()
        val created = when (val r = NativeGuard.run("prewarm.createStream") { recognizer.createStream(hotwords = hotwords) }) {
            is NativeResult.Ok -> r.value
            is NativeResult.Err -> return null
        }
        return when (NativeGuard.run("prewarm.warmUp") { warmUpStream(created, n) }) {
            is NativeResult.Ok -> created
            is NativeResult.Err -> {
                NativeGuard.runQuietly("prewarm.release") { created.release() }
                null
            }
        }
    }

    private fun appendFinalTailSilence(durationMs: Int) {
        val n = (sampleRate.toLong() * durationMs / 1000L).toInt().coerceAtLeast(0)
        if (n == 0) return
        // 用户松手通常正好卡在语音末尾；SDK 内部补尾静音，给流式模型足够右上下文完成 final。
        stream.acceptWaveform(FloatArray(n), sampleRate)
    }

    private fun flushAdaptiveFinalTail(scope: String = "session", minimumPaddingMs: Int = 0, priorDecodes: Int = 0) {
        val flushStartedNs = System.nanoTime()
        val planner = FinalTailFlushPlanner(
            stepMs = FINAL_TAIL_STEP_MS,
            maxPaddingMs = FINAL_TAIL_SILENCE_MS,
            requiredDecodes = FINAL_TAIL_REQUIRED_DECODES,
            singleDecodeMinPaddingMs = FINAL_TAIL_SINGLE_DECODE_MIN_PADDING_MS,
            minimumPaddingMs = minimumPaddingMs,
        )
        // 前缀预解码在后台已解出的块，从头解码时会在补静音之前逐个解出并计入。
        planner.recordPriorDecodes(priorDecodes)
        var decodeDurationMs = 0L
        while (!planner.isComplete && !closed.get()) {
            if (recognizer.isReady(stream)) {
                val decodeStartedNs = System.nanoTime()
                recognizer.decode(stream)
                decodeDurationMs += (System.nanoTime() - decodeStartedNs) / 1_000_000L
                planner.recordDecode()
                continue
            }
            val paddingMs = planner.nextPaddingMs()
            if (paddingMs <= 0) break
            appendFinalTailSilence(paddingMs)
            planner.recordPadding(paddingMs)
        }
        Logger.metric(
            "kind=FINAL_TAIL sessionId=$sessionId scope=$scope " +
                "paddingMs=${planner.paddingDurationMs} " +
                "decodeOpportunities=${planner.decodeOpportunities} " +
                "decodeDurationMs=$decodeDurationMs " +
                "elapsedMs=${(System.nanoTime() - flushStartedNs) / 1_000_000L} " +
                "singleDecode=${planner.decodeOpportunities == 1} " +
                "fallback=${planner.usedFallback}",
        )
    }

    private fun feedAndDecode(frame: ProcessedAudioFrame) {
        if (encoderIdleGate?.idle == true && !encoderIdleAllowed()) {
            if (!resumeEncoderFromIdle("policy-change")) return
        }
        var offset = 0
        val encoderFrameSamples = (sampleRate / 100).coerceAtLeast(1)
        val initialDecisionChunkSamples = (sampleRate / INITIAL_DECISION_CHUNKS_PER_SECOND).coerceAtLeast(1)
        while (offset < frame.raw.size && !closed.get() && !initialSilenceTimeoutSent) {
            val remaining = frame.raw.size - offset
            var chunkSize = if (!initialSpeechDetected && initialSilenceTimeoutSamples > 0L) {
                minOf(remaining, initialDecisionChunkSamples)
            } else {
                remaining
            }
            // Bound IDLE decisions on the PCM clock, before a caller-sized buffer can replace
            // the whole pre-roll. A wake consumes only this slice; the suffix stays ACTIVE.
            if (encoderIdleGate?.idle == true) {
                chunkSize = minOf(chunkSize, idleEnergyProbe!!.samplesUntilNextDecision)
            } else {
                // Match AGC's 10 ms PCM clock before accepting waveform. A restart must
                // leave the caller's unaccepted suffix for the next stream.
                chunkSize = minOf(
                    chunkSize,
                    encoderFrameSamples - (publicSamplesFed % encoderFrameSamples).toInt(),
                )
            }
            if (speakerVadEnabled) {
                effectiveSpeakerVad?.let { speakerVad ->
                    chunkSize = minOf(
                        chunkSize,
                        speakerVadScoreScheduler(speakerVad).samplesUntilNextScore(),
                    )
                }
            }
            val raw = frame.raw.copyOfRange(offset, offset + chunkSize)
            val processed = frame.processed.copyOfRange(offset, offset + chunkSize)
            if (!feedChunkAndDecode(raw, processed)) break
            offset += chunkSize
        }
        val observer = callback as? ProcessedAudioObserver
        if (observer != null && observer.audioProgressEnabled) {
            val endSample = publicSamplesFed
            postProcessor.afterPendingFinals {
                callbackHandler.post { safeCallback { observer.onAudioProcessed(endSample) } }
            }
        }
    }

    /** Fixed slices prevent audio after an armed deadline from changing the decision at that deadline. */
    private fun feedChunkAndDecode(
        rawSamples: FloatArray,
        processedSamples: FloatArray,
        replay: Boolean = false,
    ): Boolean {
        if (closed.get() || (!replay && initialSilenceTimeoutSent)) return false
        check(rawSamples.size == processedSamples.size) { "raw/processed PCM size mismatch" }

        if (!replay && !initialSpeechDetected) initialAcousticActivity?.observe(rawSamples)
        // A replayed speaker-turn suffix was already counted when it first arrived.
        if (!replay) {
            publicSamplesFed += processedSamples.size
            stablePrefixSamples += processedSamples.size
            partialPreview?.observe(processedSamples)
        }

        // 发布门禁（resolveFinal）要靠这里的窗证据判断"非空文本有没有独立于识别器的语音支撑"，
        // 与是否开机主识别无关：只在声纹开启时喂音频，会让普通转写场景的门禁因 processedWindows=0
        // 而整体放行（客户 #92 的"嗯"就是这样漏出来的）。保留的 PCM 有 UTT_MAX_SAMPLES 上限。
        effectiveSpeechBuffer.observe(rawSamples)
        speakerPcmBuffers.observe(
            rawSamples,
            // 仅机主识别时也要留 speaker-VAD 缓冲：离场检测与收尾切片都取这一段。
            captureSpeakerVad = speakerVadEnabled || targetSpeakerEnabled,
            captureFallback = targetSpeakerEnabled,
        )
        if (speakerTurnDetectionActive()) {
            effectiveSpeakerVad?.let { speakerVad ->
                speakerTurnFinalizer(speakerVad).accept(rawSamples, processedSamples)
                // Score before this deadline slice reaches the speculative stream. A confirmed
                // departure replays the slice into a clean stream, so a simultaneous native
                // endpoint cannot publish the already contaminated speculative result first.
                if (maybeTriggerSpeakerVadEndpoint(rawSamples.size)) return true
            }
        }

        // ACTIVE 时保持 PCM 全量进 ASR，让 partial 实时性不受 VAD 抖动影响。VAD 只做 gate
        // + 主动 endpoint（更敏感的尾静音切分），它们与 sherpa endpoint 规则并存：
        // 谁先触发以谁为准。IDLE（端点后的静音段）时 PCM 只进预滚环，不碰 encoder，
        // 由下面的 VAD 起音把它唤醒；见 [EncoderIdleGate]。
        val resetGenerationBefore = recognizerResetGeneration.snapshot()
        val gate = encoderIdleGate
        var energyWake = false
        if (gate != null && gate.idle) {
            gate.observe(processedSamples)
            // Guard the actual encoder input: AGC can make low-level raw speech audible.
            energyWake = idleEnergyProbe?.observe(processedSamples) == true
        } else {
            val asrR = NativeGuard.run("stream.acceptWaveform+drain") {
                stream.acceptWaveform(processedSamples, sampleRate)
                drainDecoder(isFinal = false)
            }
            if (asrR is NativeResult.Err) {
                postError(asrR.error)
                return false
            }
        }

        val v = vad ?: return true
        if (recognizerResetGeneration.changedSince(resetGenerationBefore)) {
            resetVadGateState()
            return true
        }

        // silero 保持使用调用方原始 PCM，避免 AGC 改变 VAD/endpoint 分段。acceptWaveform
        // 强约束 windowSize=512；按 chunk 切片喂入，剩余样本进 vadCarry 等下次拼回。
        val merged = if (vadCarry.isEmpty()) rawSamples else vadCarry + rawSamples
        var i = 0
        var anySpeech = false
        var anySilence = false
        while (i + vadWindowSize <= merged.size) {
            val win = merged.copyOfRange(i, i + vadWindowSize)
            NativeGuard.runQuietly("vad.acceptWaveform") { v.acceptWaveform(win) }
            vadProcessedSamples += vadWindowSize
            while (!v.empty()) {
                val segment = v.front()
                vadLastSpeechEndSample = segment.start.toLong() + segment.samples.size
                v.pop()
            }
            if (v.isSpeechDetected()) anySpeech = true else anySilence = true
            i += vadWindowSize
        }
        vadCarry = if (i < merged.size) merged.copyOfRange(i, merged.size) else FloatArray(0)

        when {
            anySpeech -> {
                effectiveSpeechBuffer.confirmSpeech()
                // 任何一个窗口看到 speech，就把累计静音清零。中间夹杂少量静音窗口
                // （正常说话时 vad 在 0.5 阈值附近抖动）不会被误判成结束。
                svHopSpeechSeen = true
                if (!vadSpeechActive) {
                    vadSpeechActive = true
                    Logger.d("session $sessionId VAD speech onset")
                    postSpeechBeginIfNeeded()
                    if (!replay && lastPartialText.isEmpty()) partialPreview?.start()
                }
                initialSpeechDetected = true
                trailingSilenceMs = 0
                vadEndpointRecheckSample = 0
                // 语音进行中：按自适应间隔（2–4s 新语音、单次预算内）把 final 滑窗嵌入
                // 提前算好缓存；句末要打分的句子都运行。
                maybeSubmitSpeakerSpeculation(speechActive = true, reason = "speech-active")
            }
            !initialSpeechDetected && !initialSilenceTimeoutSent && initialSilenceTimeoutSamples > 0L -> {
                initialSilenceSamples += i.toLong()
                if (
                    initialSilenceSamples >= initialSilenceDeadlineSamples &&
                    !initialSilenceGraceGranted &&
                    initialSilenceConfirmationGraceSamples > 0L &&
                    (initialAcousticActivity?.hasRecentActivity() == true ||
                        initialAcousticActivity?.hasSpeechLikeActivity() == true)
                ) {
                    initialSilenceGraceGranted = true
                    initialSilenceDeadlineSamples += initialSilenceConfirmationGraceSamples
                    Logger.d(
                        "session $sessionId initial silence confirmation grace granted: " +
                            "deadlineSamples=$initialSilenceDeadlineSamples",
                    )
                } else if (initialSilenceSamples >= initialSilenceDeadlineSamples) {
                    if (initialSilenceGraceGranted &&
                        initialAcousticActivity?.hasRecentSpeechLikeActivity() == true
                    ) {
                        initialSpeechDetected = true
                        initialSilenceSamples = 0L
                        Logger.d("session $sessionId initial silence disarmed by speech-like acoustic activity")
                        return true
                    }
                    if (initialSilenceGraceGranted) {
                        val probe = probeInitialSpeechAtTimeout()
                        if (probe == true) return true
                        if (probe == null) return false
                    }
                    initialSilenceTimeoutSent = true
                    Logger.i("session $sessionId VAD initial silence timeout")
                    callbackHandler.post {
                        safeCallback { callback.onInitialSilenceTimeout() }
                    }
                    return false
                }
            }
            anySilence && vadSpeechActive -> {
                // 仅在曾经有 speech 之后才累计静音；进入主动 endpoint 判定。
                // Include carry from earlier submissions in each completed VAD window.
                // Native segment.end excludes its silence-confirmation window. Include it in vadEnd.
                trailingSilenceMs = if (vadLastSpeechEndSample >= 0) {
                    ((vadProcessedSamples - vadLastSpeechEndSample) * 1000L / sampleRate).toInt()
                } else {
                    trailingSilenceMs + (i * 1000L / sampleRate).toInt()
                }
                // 语音已结束、vadEnd 等待期：投机刷新保持 final 窗缓存完整，
                // 让端点同步现算被等待期吃掉（与鸿蒙语音结束点投机同口径）。
                maybeSubmitSpeakerSpeculation(speechActive = false, reason = "vad-trailing-silence")
                if (activeEpSilenceMs > 0 && trailingSilenceMs >= activeEpSilenceMs &&
                    publicSamplesFed >= vadEndpointRecheckSample
                ) {
                    // A VAD silence decision cannot discard real frames still pending in ASR.
                    // Inspect disposable native state; never publish its padded hypothesis.
                    val probe = NativeGuard.run("vad.pendingSpeech") {
                        recognizer.getVadEndpointWaitSeconds(stream, activeEpSilenceMs / 1000f)
                    }
                    if (probe is NativeResult.Err) {
                        postError(probe.error)
                        return false
                    }
                    val waitSeconds = (probe as NativeResult.Ok).value
                    if (waitSeconds > 0f) {
                        // Recheck on the PCM clock when the revealed speech can meet vadEnd
                        // and pending tokens can reach a natural decode. No wall-clock timer.
                        vadEndpointRecheckSample = publicSamplesFed + ceil(waitSeconds * sampleRate).toLong()
                    } else {
                        Logger.d(
                            "session $sessionId VAD active endpoint after ${trailingSilenceMs}ms silence",
                        )
                        vadSpeechActive = false
                        trailingSilenceMs = 0
                        triggerVadActiveEndpoint()
                    }
                }
            }
        }
        if (gate != null && gate.idle && (anySpeech || energyWake)) {
            return resumeEncoderFromIdle(if (anySpeech) "vad-onset" else "energy")
        }
        return true
    }

    /** 本会话当前是否允许进入 IDLE：这些模式都假设 stream 持有全部音频，不门控。 */
    private fun encoderIdleAllowed(): Boolean =
        encoderIdleGate != null &&
            !targetSpeakerEnabled &&
            !speakerVadEnabled &&
            (initialSpeechDetected || initialSilenceTimeoutSamples <= 0L)

    /** Only a fresh stream after a confirmed silence boundary may skip encoder input. */
    private fun maybeEnterEncoderIdle(reason: String) {
        val gate = encoderIdleGate ?: return
        if (gate.idle || !encoderIdleAllowed()) return
        gate.enterIdle()
        idleEnergyProbe?.arm()
        idleStreamSamplesBeforeGap = (publicSamplesFed - streamStartSample).coerceAtLeast(0L)
        Logger.metric(
            "kind=STREAM_TRANSITION sessionId=$sessionId action=encoder-idle reason=$reason " +
                "publicSamples=$publicSamplesFed streamStartSample=$streamStartSample",
        )
    }

    /**
     * 退出 IDLE：把预滚（最近 [ENCODER_IDLE_PREROLL_MS] 内的 PCM）一次性送进 encoder 并解码。
     * native 时间戳以上次 reset 为原点；IDLE 期间 stream 没收音频，所以原点要从预滚起点
     * 再往前挪 reset 之后、进入 IDLE 之前已送入的那一点样本，公开时间轴才不受门控影响。
     */
    private fun resumeEncoderFromIdle(reason: String): Boolean {
        val gate = encoderIdleGate ?: return true
        if (!gate.idle) return true
        val preRoll = gate.resume()
        idleEnergyProbe?.disarm()
        streamStartSample = publicSamplesFed - preRoll.size - idleStreamSamplesBeforeGap
        idleStreamSamplesBeforeGap = 0L
        Logger.metric(
            "kind=STREAM_TRANSITION sessionId=$sessionId action=encoder-resume reason=$reason " +
                "preRollMs=${preRoll.size * 1000L / sampleRate}",
        )
        if (preRoll.isEmpty()) return true
        val r = NativeGuard.run("stream.acceptWaveform(resume)+drain") {
            stream.acceptWaveform(preRoll, sampleRate)
            drainDecoder(isFinal = false)
        }
        if (r is NativeResult.Err) {
            postError(r.error)
            return false
        }
        return true
    }

    /**
     * 声学活动只说明“可能有人说话”。有界确认窗结束时强制刷新 ASR：有 text/token 时保留为
     * non-last final 并继续 session；仍为空才允许上层按初始静音结束。
     */
    private fun probeInitialSpeechAtTimeout(): Boolean? {
        val r = NativeGuard.run("initialSilence.inputFinished+probe") {
            appendFinalTailSilence(INITIAL_SILENCE_PROBE_TAIL_MS)
            stream.inputFinished()
            drainDecoder(isFinal = true, postEndpointOnEndpoint = false, suppressEmptyFinal = true)
        }
        return when (r) {
            is NativeResult.Ok -> r.value
            is NativeResult.Err -> {
                postError(r.error)
                null
            }
        }
    }

    /**
     * VAD 检测到 speech 后尾静音 ≥ [activeEpSilenceMs] 时调用：复用 stop 路径的
     * inputFinished + drain(isFinal=true)，让当前 stream 出 final 并按结果决定硬/软重启。
     */
    private fun triggerVadActiveEndpoint() {
        if (vad == null) return
        // inputFinished can yield a final without satisfying native endpoint rules; announce
        // this public boundary first and prevent a duplicate native endpoint event.
        postEndpoint()
        val streamBeforeEndpoint = stream
        val r = NativeGuard.run("vad.activeEndpoint") {
            stream.inputFinished()
            drainDecoder(isFinal = true, postEndpointOnEndpoint = false)
        }
        if (r is NativeResult.Err) {
            postError(r.error)
            return
        }
        vadCarry = FloatArray(0)
        resetSpeakerVadState()
        if (stream !== streamBeforeEndpoint) maybeEnterEncoderIdle("vad-silence")
    }

    /**
     * 目标说话人离场时调用：主动派发 endpoint 事件，再复用 inputFinished + final flush 路径。
     */
    private fun triggerSpeakerVadEndpoint() {
        if (vad == null) return
        val split = svPendingSplit
        svPendingSplit = null
        if (split != null) {
            commitCleanSpeakerTurn(split)
            return
        }
        postEndpoint()
        val r = NativeGuard.run("speakerVad.activeEndpoint") {
            stream.inputFinished()
            drainDecoder(isFinal = true, postEndpointOnEndpoint = false)
        }
        if (r is NativeResult.Err) {
            postError(r.error)
            return
        }
        vadCarry = FloatArray(0)
        resetSpeakerVadState()
    }

    /**
     * 解出当前 stream 的所有结果并 dispatch；isFinal=true 时把当前残留文本作为 final 发出。
     */
    private fun drainDecoder(
        isFinal: Boolean,
        postEndpointOnEndpoint: Boolean = true,
        restartAfterFinal: Boolean = true,
        isLastFinal: Boolean = false,
        suppressEmptyFinal: Boolean = false,
    ): Boolean {
        while (recognizer.isReady(stream)) {
            recognizer.decode(stream)
        }

        if (recognizer.isEndpoint(stream)) {
            metrics.onEndpointDetected()
            val endpointReason = recognizer.getEndpointReason(stream)
            val r = recognizer.getResult(stream)
            markInitialSpeechDetected(r)
            if (!isFinal) announceAsrSpeechIfNeeded(r)
            val decoded = discardInitialSilenceTimeoutResult(toAsrResult(r), initialSilenceTimeoutSent)
            val hasEvidence = decoded.text.isNotEmpty() || decoded.tokens.isNotEmpty()
            metrics.onRawFinalReady()
            if (postEndpointOnEndpoint) postEndpoint()
            val finalResult = prepareFinal(decoded, hasEvidence, isLastFinal)
            if ((!suppressEmptyFinal || hasEvidence) && finalResult != null) {
                postFinalToProcessor(finalResult)
            } else {
                metrics.onEndpointDiscarded()
            }
            if (restartAfterFinal) {
                transitionAfterNativeEndpoint(endpointReason, hasEvidence, isFinal)
            } else {
                lastPartialText = ""
            }
            return hasEvidence
        }

        if (!isFinal) maybeCommitStablePrefix()
        val r = recognizer.getResult(stream)
        markInitialSpeechDetected(r)
        if (!isFinal) announceAsrSpeechIfNeeded(r)
        val decoded = discardInitialSilenceTimeoutResult(toAsrResult(r), initialSilenceTimeoutSent)
        val hasEvidence = decoded.text.isNotEmpty() || decoded.tokens.isNotEmpty()
        if (isFinal) {
            metrics.onRawFinalReady()
            val finalResult = prepareFinal(decoded, hasEvidence, isLastFinal)
            if ((!suppressEmptyFinal || hasEvidence) && finalResult != null) {
                postFinalToProcessor(finalResult)
            }
            if (restartAfterFinal) restartStreamAfterUtterance(r) else lastPartialText = ""
        } else {
            // 正式 stream 已出字：本会话的首字已有，预览到此为止，之后只发正式 partial。
            if (r.text.isNotEmpty()) {
                partialPreview?.finishForSession()
                restartPrewarmer?.prepare(currentHotwords)
            }
            if (r.text != lastPartialText) {
                lastPartialText = r.text
                postPartial(toAsrResult(r))
            }
        }
        return hasEvidence
    }

    private fun markInitialSpeechDetected(result: OnlineRecognizerResult) {
        if (initialSilenceTimeoutSent || result.text.isEmpty() && result.tokens.isEmpty()) return
        initialSpeechDetected = true
        initialSilenceSamples = 0L
    }

    private fun announceAsrSpeechIfNeeded(r: OnlineRecognizerResult) {
        if (initialSilenceTimeoutSent) return
        postSpeechBeginIfNeeded(r.text.isNotEmpty() || r.tokens.isNotEmpty())
    }

    private fun postSpeechBeginIfNeeded(hasEvidence: Boolean = true) {
        if (!speechBoundarySignals.observeSpeech(hasEvidence)) return
        callbackHandler.post {
            safeCallback { callback.onSpeechBegin() }
        }
    }

    private fun discardInitialSilenceTimeoutResult(result: AsrResult, timedOut: Boolean): AsrResult {
        if (!timedOut) return result
        return result.copy(
            text = "",
            tokens = emptyList(),
            timestamps = emptyList(),
            tokenConfidences = emptyList(),
        )
    }

    /**
     * endpoint / VAD 切句后是否硬重启 stream。
     *
     * 软 reset 会保留 encoder cache。连续短指令（如「创建一个警单」「打开警信」）快速重复时，
     * cache 仍停留在上一句尾部的「持续语音」偏置，下一句开头容易被解成 blank（只剩「信」「创建」等残片）。
     * 有实际解码内容时一律硬重启 + 静音预热，与 session 冷启动同理。
     */
    private fun shouldHardRestartAfter(r: OnlineRecognizerResult): Boolean {
        return r.text.isNotBlank() || r.tokens.isNotEmpty()
    }

    private fun restartStreamAfterUtterance(r: OnlineRecognizerResult) {
        leaveSpeakerTurnUtterance()
        if (shouldHardRestartAfter(r)) {
            hardRestartStream()
        } else {
            NativeGuard.runQuietly("recognizer.reset") { recognizer.reset(stream) }
            streamStartSample = publicSamplesFed
            NativeGuard.runQuietly("vad.reset") { vad?.reset() }
            vadProcessedSamples = 0
            vadLastSpeechEndSample = -1
            resetSpeakerVadState()
        }
        recognizerResetGeneration.markReset()
        resetStablePrefixSchedule()
        lastPartialText = ""
    }

    private fun transitionAfterNativeEndpoint(
        endpointReason: com.k2fsa.sherpa.onnx.OnlineEndpointReason,
        hasEvidence: Boolean,
        isFinalFlush: Boolean,
    ) {
        var silentFreshStream = false
        when (NativeEndpointTransitionPolicy.decide(endpointReason, hasEvidence, isFinalFlush)) {
            NativeEndpointTransition.NATIVE_CHECKPOINT -> {
                if (recognizer.commitRule3Segment(stream)) {
                    // Native CommitRule3Segment calls s->Reset(), restarting segment timestamps at 0.
                    streamStartSample = publicSamplesFed
                    Logger.metric(
                        "kind=STREAM_TRANSITION sessionId=$sessionId action=native-checkpoint " +
                            "reason=${endpointReason.metricName()} evidence=$hasEvidence",
                    )
                } else {
                    Logger.w("session $sessionId native Rule3 checkpoint rejected; hard restarting stream")
                    logHardRestartOutcome(endpointReason, hasEvidence, hardRestartStream())
                }
            }
            NativeEndpointTransition.HARD_RESTART -> {
                val hardRestarted = hardRestartStream()
                logHardRestartOutcome(endpointReason, hasEvidence, hardRestarted)
                // Rule3 bounds segment length; it says nothing about silence. A soft reset
                // also retains native context and cannot safely omit an interval of PCM.
                silentFreshStream = hardRestarted &&
                    (endpointReason == com.k2fsa.sherpa.onnx.OnlineEndpointReason.RULE1 ||
                        endpointReason == com.k2fsa.sherpa.onnx.OnlineEndpointReason.RULE2)
            }
        }
        recognizerResetGeneration.markReset()
        resetStablePrefixSchedule()
        lastPartialText = ""
        if (silentFreshStream) maybeEnterEncoderIdle(endpointReason.metricName())
    }

    private fun resetStablePrefixSchedule() {
        stablePrefixSamples = 0L
        nextStablePrefixCheckSamples = stablePrefixIntervalSamples
    }

    private fun maybeCommitStablePrefix() {
        if (stablePrefixIntervalSamples <= 0L ||
            stablePrefixSamples < nextStablePrefixCheckSamples
        ) return
        if (recognizer.commitStablePrefix(stream)) {
            Logger.metric(
                "kind=STREAM_TRANSITION sessionId=$sessionId action=stable-prefix-commit",
            )
            resetStablePrefixSchedule()
        } else {
            nextStablePrefixCheckSamples = stablePrefixSamples + sampleRate
        }
    }

    private fun com.k2fsa.sherpa.onnx.OnlineEndpointReason.metricName(): String =
        "native-${name.lowercase()}"

    private fun logHardRestartOutcome(
        endpointReason: com.k2fsa.sherpa.onnx.OnlineEndpointReason,
        hasEvidence: Boolean,
        hardRestarted: Boolean,
    ) {
        val action = if (hardRestarted) "hard-restart" else "soft-reset-fallback"
        Logger.metric(
            "kind=STREAM_TRANSITION sessionId=$sessionId action=$action " +
                "reason=${endpointReason.metricName()} evidence=$hasEvidence",
        )
    }

    private fun hardRestartStream(): Boolean {
        if (closed.get()) return false
        val prewarmed = restartPrewarmer?.take(currentHotwords)
        val r: NativeResult<OnlineStream> = if (prewarmed != null) {
            NativeResult.Ok(prewarmed)
        } else {
            NativeGuard.run("recognizer.createStream(hardRestart)") {
                recognizer.createStream(hotwords = currentHotwords)
            }
        }
        when (r) {
            is NativeResult.Ok -> {
                val old = stream
                stream = r.value
                streamStartSample = publicSamplesFed
                NativeGuard.runQuietly("oldStream.release") { old.release() }
                // stream 重建意味着上一段已结束；同步 reset VAD 让 onset 重新走
                NativeGuard.runQuietly("vad.reset(hardRestart)") { vad?.reset() }
                vadProcessedSamples = 0
                vadLastSpeechEndSample = -1
                vadSpeechActive = false
                trailingSilenceMs = 0
                vadCarry = FloatArray(0)
                leaveSpeakerTurnUtterance()
                resetSpeakerVadState()
                Logger.i("session $sessionId hard-restarted stream after long utterance")
                if (prewarmed != null) {
                    // 与 warmUpEncoder 成功后的状态一致：预热已在后台完成。
                    lastPartialText = ""
                } else {
                    warmUpEncoder(RESTART_STREAM_WARMUP_DURATION_MS)
                }
                Logger.metric("kind=RESTART_PREWARM sessionId=$sessionId used=${prewarmed != null}")
                restartPrewarmer?.prepare(currentHotwords)
                return true
            }
            is NativeResult.Err -> {
                Logger.w(
                    "session $sessionId hard restart failed, fallback to soft reset: ${r.error.message}",
                )
                NativeGuard.runQuietly("recognizer.reset(hardRestartFallback)") {
                    recognizer.reset(stream)
                }
                streamStartSample = publicSamplesFed
                leaveSpeakerTurnUtterance()
                resetSpeakerVadState()
                return false
            }
        }
    }

    /**
     * 一句话结束、stream 重建或 reset 时调用：新流是一次新的进入，旧的"离场后待确认"不能继承。
     * 否则换人切分后只要后缀被拒绝一次，`svRejectCurrentUtterance` 就永远等于 true，机主再说话
     * 时无论分数多高都被拒绝（缺陷 #100 真机实测：机主第二句 0.754 仍被拒），而清除该标志的
     * 唯一出口又在"发布机主 final 之后"，形成死锁。与鸿蒙 `restartRejectedSpeakerTurn` 同义；
     * 重放的后缀仍按新证据重新打分，非机主相似度 0.1~0.2 仍会被拒（缺陷 #87 的拦截不变）。
     */
    private fun leaveSpeakerTurnUtterance() {
        svAwaitingTargetAfterDeparture = false
    }

    private fun toAsrResult(r: OnlineRecognizerResult): AsrResult = toAsrResult(r, streamStartSample)

    /** [startSample] is the session-global sample where this result's stream (or replayed buffer) began. */
    private fun toAsrResult(r: OnlineRecognizerResult, startSample: Long): AsrResult {
        val tokenList = r.tokens.toList()
        val offsetSeconds = startSample.toFloat() / sampleRate
        val tsList = r.timestamps.map { it + offsetSeconds }
        val probList = r.ysProbs.toList()
        val confidence = if (probList.isNotEmpty()) {
            val mean = probList.sum() / probList.size
            exp(mean.toDouble()).toFloat().coerceIn(0.0f, 1.0f)
        } else {
            1.0f
        }
        return AsrResult(
            text = r.text,
            rawText = r.text,
            confidence = confidence,
            tokens = tokenList,
            timestamps = tsList,
            tokenConfidences = probList.map { exp(it.toDouble()).toFloat().coerceIn(0.0f, 1.0f) },
        )
    }

    // -------- 目标说话人门控（decoder 线程） --------

    /**
     * 段末门控：对 utterance 缓冲打分并给 [raw] 打标（speakerScore / isTargetSpeaker），或原样放行。
     * 调用后必清空 utterance 缓冲。
     *
     * 放行（返回不带 speaker 字段的 raw）的情况：开关关闭 / 未注册目标 / 无 ASR 语音证据 /
     * extractor 技术上无法产生 embedding。真正"过滤非目标"由 [dispatchFinal] 依据
     * isTargetSpeaker==false 改派
     * onFinalRejected 完成；这里只负责打分与打标，保证 metrics / 后处理时序与未启用时一致。
     */
    private fun prepareFinal(
        raw: AsrResult,
        hasEvidence: Boolean,
        isLast: Boolean,
        forceReject: Boolean = false,
    ): AsrResult? {
        val terminal = raw.copy(isLast = isLast)
        val boundary = effectiveSpeechBuffer.resolveFinal(terminal.text, hasEvidence, isLast)
        if (!boundary.publish) {
            if (terminal.text.isNotEmpty()) {
                Logger.metric(
                    "kind=RESULT_SUPPRESSED sessionId=$sessionId reason=${boundary.reason} " +
                        "hasEvidence=$hasEvidence textChars=${terminal.text.length} isLast=$isLast",
                )
            }
            if (speakerVadEnabled) speakerPcmBuffers.clearNativeSegment()
            return suppressedFinalReplacement(isLast)
        }
        val fallbackSamples = if (targetSpeakerEnabled) {
            speakerPcmBuffers.fallbackSamples()
        } else {
            FloatArray(0)
        }
        // 缓冲代在取样本时同步捕获：下面 clearAll 会递增代号，打分必须绑到本句所属的
        // 那一代，投机缓存的命中/写入才不会跨代。
        val fallbackEpoch = speakerPcmBuffers.fallbackEpoch()
        speakerPcmBuffers.clearAll()

        var prepared = terminal
        if (shouldScoreSpeakerFinal(targetSpeakerEnabled, speakerVadEnabled)) {
            val target = targetEmbedding
            val verifier = ensureVerifier()
            val minSamples = engineImpl.targetSpeakerConfig
                ?.let { speakerScoreMinimumSamples(it.minSegSec, sampleRate) }
                ?: Int.MAX_VALUE
            val selection = selectSpeakerScoreSamples(
                boundary.samples,
                fallbackSamples,
                minSamples,
                hasEvidence,
            )
            Logger.d(
                "session $sessionId " + speakerScoreSelectionDiagnostic(
                    selection,
                    boundary.samples.size,
                    fallbackSamples.size,
                    minSamples,
                    sampleRate,
                    hasEvidence,
                ),
            )
            if (selection.source == SpeakerScoreSource.UTTERANCE) {
                postDebug(
                    "speaker score fallback: effectiveSpeech=" +
                        "${boundary.samples.size * 1000L / sampleRate}ms, " +
                        "utterancePcm=${fallbackSamples.size * 1000L / sampleRate}ms",
                )
            }
            if (target != null && verifier != null && selection.samples.isNotEmpty()) {
                // final 用多尺度模板（整文件 + 2 s 分段）取最大；没有分段模板时退回整文件模板。
                val finalTemplates = if (targetFinalTemplates.size > 1) targetFinalTemplates else targetTemplates
                val speculator = speakerSpeculator
                speculator?.resetConsumeStats()
                val windowEmbedding = speakerWindowEmbeddingResolver(fallbackEpoch)
                val score = if (finalTemplates.size > 1) {
                    verifier.segmentScoreAny(selection.samples, finalTemplates, windowEmbedding)
                } else {
                    verifier.segmentScore(selection.samples, target, windowEmbedding)
                }
                speculator?.let {
                    val stats = it.consumeStatsSnapshot()
                    Logger.metric(
                        "kind=SPEAKER_FINAL_SCORE sessionId=$sessionId phase=consumed " +
                            "pcmMs=${selection.samples.size * 1000L / sampleRate} " +
                            "windows=${stats[0]} cached=${stats[1]} ${speakerMemoTag()}",
                    )
                }
                if (score != null) {
                    val callerThreshold = engineImpl.targetSpeakerConfig?.threshold ?: DEFAULT_TS_THRESHOLD
                    // 句级业务门与流式换人检测用同一把尺子（与鸿蒙 Runtime 对齐）。鼎桥层把调用方阈值
                    // 设为 -1 只打分，若句级门按 -1 放行，非机主一跳 0.39 的误确认就会让随后 0.29 的
                    // 非机主片段原样发布（缺陷 #102："到了事情的全"漏出）。
                    val threshold = effectiveSpeakerVad
                        ?.takeIf { speakerTurnDetectionActive() }
                        ?.let { max(callerThreshold, it.threshold) }
                        ?: callerThreshold
                    // 流式机器没确认过目标的句子（换人瞬间接上的 1~2 s 短句就是这种），
                    // 只剩句级分可依，需同时过调用方阈值和实测空带下沿。
                    // 离场后重放的句子还没重新确认目标，即使流式状态仍是"已确认"也要用
                    // 收紧后的未确认门限；否则 0.352 这种非机主分数会擦着调用方阈值 0.35 过线。
                    val gate = speakerFinalGateScore(
                        threshold,
                        !svAwaitingTargetAfterDeparture && speakerStreamingConfirmCounts(
                            svTargetConfirmed, svTargetPublishedInSession, svBestTargetScore,
                        ),
                    )
                    prepared = terminal.copy(speakerScore = score, isTargetSpeaker = score >= gate)
                }
            }
        }
        val effectiveThreshold = effectiveSpeakerVad
            ?.takeIf { speakerTurnDetectionActive() }
            ?.let { max(engineImpl.targetSpeakerConfig?.threshold ?: DEFAULT_TS_THRESHOLD, it.threshold) }
            ?: (engineImpl.targetSpeakerConfig?.threshold ?: DEFAULT_TS_THRESHOLD)
        val arrivalFloor = speakerFinalGateScore(effectiveThreshold, targetConfirmed = false)
        val prefixScore = prepared.speakerScore
        if (forceReject && (prefixScore == null || prefixScore < arrivalFloor)) {
            // 到达侧切分的前缀：未过未确认安全门限（0.45+）时按非机主拒绝；已过安全门限则允许发布。
            return prepared.copy(speakerScore = prefixScore ?: svLastScore, isTargetSpeaker = false)
        }
        val reject = shouldRejectSpeakerVadFinal(
            // 仅机主识别时同样要执行"离场后重新确认"的拒绝：否则被切下来的非机主段只要
            // 句级分越过未确认下沿（实测 0.461 对 0.45）就会被当机主发布。
            speakerVadEnabled || targetSpeakerEnabled,
            svRejectCurrentUtterance,
            svTargetConfirmed,
            prepared.isTargetSpeaker,
        )
        if (reject) {
            svPrecededByRejectedUtterance = true
            val score = prepared.speakerScore ?: svLastScore.takeIf { hasEvidence }
            return prepared.copy(speakerScore = score, isTargetSpeaker = false)
        }
        // 真正发布了一条机主 final，才认为换人后的重放段重新确认了目标。
        if (prepared.isTargetSpeaker == true) {
            svAwaitingTargetAfterDeparture = false
            svTargetPublishedInSession = true
            svPrecededByRejectedUtterance = false
        } else if (hasEvidence) {
            svPrecededByRejectedUtterance = false
        }
        return prepared
    }

    /** 声纹 embedding 记忆的累计命中/现算次数，附在打分指标后供真机分段报告。 */
    private fun speakerMemoTag(): String =
        speakerVerifier?.memoStats()?.let { "memoHits=${it[0]} memoMisses=${it[1]}" } ?: ""

    /** 懒加载声纹打分器（仅 decoder 线程）。extractor 不可用时返回 null（门控降级为放行）。 */
    private fun ensureVerifier(): SpeakerVerifier? {
        speakerVerifier?.let { return it }
        val tsc = engineImpl.targetSpeakerConfig ?: return null
        val extractor = engineImpl.obtainSpeakerExtractor() ?: run {
            Logger.w("session $sessionId target speaker enabled but extractor unavailable; gating disabled")
            return null
        }
        val verifier = SpeakerVerifier(
            extractor = extractor,
            sampleRate = sampleRate,
            winSec = tsc.winSec,
            hopSec = tsc.hopSec,
            scoreLock = speakerScoreLock,
        )
        speakerSpeculator = SpeakerFinalScoreSpeculator(
            sampleRate = sampleRate,
            winSamples = (tsc.winSec * sampleRate).toInt().coerceAtLeast(1),
            hopSamples = (tsc.hopSec * sampleRate).toInt().coerceAtLeast(1),
            scoreLock = speakerScoreLock,
            extractEmbedding = { samples -> verifier.extractEmbeddingForSpeculation(samples) },
            onMetric = { message -> Logger.metric("session $sessionId $message") },
        )
        speakerVerifier = verifier
        return verifier
    }

    /**
     * 目标说话人 VAD：speech-active 期间按固定 hop 对 utterance 尾窗做声纹打分。
     *
     * 状态机分两段：
     * 1. 先看到目标人（score >= threshold），确认当前 speech 段确实属于目标人；
     * 2. 确认后若连续低于阈值，认为目标人离场，主动 endpoint。
     */
    /** 流式换人检测是否运行：Speaker VAD 显式开启，或仅开机主识别且已有注册向量与窗口配置。 */
    private fun speakerTurnDetectionActive(): Boolean = shouldRunSpeakerTurnDetection(
        speakerVadEnabled = speakerVadEnabled,
        targetSpeakerEnabled = targetSpeakerEnabled,
        hasTargetEmbedding = targetEmbedding != null,
        hasWindowConfig = effectiveSpeakerVad != null,
    )

    /**
     * 语音进行中/静音保持期的投机刷新门控（decoder 线程调用）。
     *
     * 句末要打分的句子都运行：机主未确认、离场后或本句已判拒时 final 照样要算分（分数随结果
     * 交给调用方），不提前算就要在端点后同步现算整句的窗（20 s 长句约 2 s）。这里只是把同一组窗
     * 提前算好，缓存按窗 PCM 校验和命中，分数逐位不变。间隔、预算与缓冲快照由
     * [SpeakerFinalScoreSpeculator] 判定。缓冲代由 [SpeakerPcmBuffers.fallbackEpoch]
     * 给出，换代后旧代任务自动中止、缓存自动清空。
     */
    private fun maybeSubmitSpeakerSpeculation(speechActive: Boolean, reason: String) {
        val speculator = speakerSpeculator ?: return
        if (closed.get() || stopped.get()) return
        if (engineImpl.sharesBigCoresWithVoiceprint) return
        if (!shouldScoreSpeakerFinal(targetSpeakerEnabled, speakerVadEnabled)) return
        val epoch = speakerPcmBuffers.fallbackEpoch()
        speculator.maybeSubmitRefresh(
            bufferLength = speakerPcmBuffers.fallbackSampleCountPublic(),
            bufferProvider = { speakerPcmBuffers.fallbackSamples() },
            epoch = epoch,
            observedSample = speakerPcmBuffers.fallbackObservedCount().toLong(),
            speechActive = speechActive,
            reason = reason,
        )
    }

    /** 端点 final 打分的窗嵌入解析器：仅复用投机缓存，未命中交由 SpeakerVerifier 限窗抽样现算。 */
    private fun speakerWindowEmbeddingResolver(
        utteranceEpoch: Long,
    ): ((FloatArray, Int) -> FloatArray?)? {
        val speculator = speakerSpeculator ?: return null
        return { samples, start ->
            speculator.cachedWindowEmbedding(samples, utteranceEpoch, start)
        }
    }

    private fun maybeTriggerSpeakerVadEndpoint(samplesInChunk: Int): Boolean {
        val speakerVad = effectiveSpeakerVad ?: return false
        // 未开 Speaker VAD、只开机主识别时也运行同一套换人检测：离场切分与带语音证据的
        // pre-target 端点都生效，静音窗口两者都不触发（见下方两处判定）。
        if (!speakerVadEnabled && (!targetSpeakerEnabled || targetEmbedding == null)) return false
        val scheduler = speakerVadScoreScheduler(speakerVad)
        if (!scheduler.observe(samplesInChunk)) return false
        // 这一跳窗口有没有 VAD 确认的语音：与鸿蒙 speakerVadSpeechWasActive() 同义，
        // 既决定低分窗口能否构成离场，也决定 pre-target 能否强制端点。
        val speechWasActive = svHopSpeechSeen
        svHopSpeechSeen = false
        val target = targetEmbedding ?: return false
        val verifier = ensureVerifier() ?: return false
        val finalizer = speakerTurnFinalizer(speakerVad)

        val winSamples = (speakerVad.winSec * sampleRate).toInt().coerceAtLeast(1)
        val scoreStartNs = System.nanoTime()
        val score = if (targetTemplates.size > 1) {
            verifier.windowScoreAny(speakerPcmBuffers.speakerVadTail(winSamples), targetTemplates)
        } else {
            verifier.windowScore(speakerPcmBuffers.speakerVadTail(winSamples), target)
        }
            ?: return false
        val state = finalizer.observeScore(scheduler.totalSamples, score, speakerVad.threshold, speechWasActive)
        syncSpeakerTurnState(finalizer)
        val scoreElapsedMs = (System.nanoTime() - scoreStartNs) / 1_000_000.0
        val scoreRtf = scoreElapsedMs / (winSamples * 1000.0 / sampleRate)
        when (state) {
            SpeakerTurnScoreState.TARGET_CONFIRMED -> {
                Logger.d("session $sessionId speaker vad target confirmed: score=$score")
                postSpeakerVadDebug("target_confirmed", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                // 到达侧切分（缺陷 #102）：机主说过话之后别人接话、机主再接回来，若停顿短于 vadEnd，
                // 两人会并成一句，整句分数被机主抬高后把别人的话一起发布（实测 0.83 发布
                // "主要路主路开走了。好的，请把…"）。换人检测原来只切"机主 → 非机主"方向；这里在
                // 目标刚确认、且这句确认之前已有带语音的低分窗口时，把确认窗口起点之前切下来拒绝。
                // 只在本会话已发布过机主 final 后启用，不改会话开头短指令的行为（缺陷 #97）。
                if (svTargetPublishedInSession && vadSpeechActive) {
                    val arrival = finalizer.resolveArrival(
                        (sampleRate * ARRIVAL_MIN_PREFIX_SPEECH_SEC).toInt(),
                        (sampleRate * ARRIVAL_MIN_PREFIX_SPEECH_NO_VALLEY_SEC).toInt(),
                        allowZeroLowHopCarryover = svPrecededByRejectedUtterance,
                    )
                    if (arrival != null) {
                        svPendingSplit = arrival
                        Logger.metric(
                            "kind=SPEAKER_TURN sessionId=$sessionId decision=contain-on-arrival " +
                                "cutSample=${arrival.cutSample} reason=${finalizer.lastResolutionReason()}",
                        )
                        vadSpeechActive = false
                        trailingSilenceMs = 0
                        triggerSpeakerVadEndpoint()
                        return true
                    }
                    Logger.metric(
                        "kind=SPEAKER_TURN sessionId=$sessionId decision=arrival-kept " +
                            "reason=${finalizer.lastResolutionReason()}",
                    )
                }
                return false
            }
            SpeakerTurnScoreState.TARGET_ACTIVE -> {
                // 机主掉分后又回来：保留已做的前缀预解码，之后再掉分时只延长新增的一段（startSpeakerPrefixPredecode）。
                // 同一句里之后的切点只会更晚，提交时只补喂 [已预解码, 切点)，取用前按句起点/热词/样本校验和核对，
                // 对不上就从头解码，结果不变。此前在这里丢弃，结尾才切分时只能整段重解（真机 f23c806 结尾重解
                // 5.5 s 前缀 1.6~1.9 s）。句子结束、换句重置、会话关闭时仍丢弃（resetSpeakerVadState / close）。
                postSpeakerVadDebug("target_active", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                return false
            }
            SpeakerTurnScoreState.WAITING_TARGET -> {
                postSpeakerVadDebug("waiting_target", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                return false
            }
            SpeakerTurnScoreState.BELOW -> {
                // 带语音的低分窗口：可能换人，先在后台预解码安全前缀（与鸿蒙在 below 跳启动一致）。
                if (speechWasActive) startSpeakerPrefixPredecode(finalizer)
                postSpeakerVadDebug("below", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                return false
            }
            SpeakerTurnScoreState.PRE_TARGET -> {
                if (!speechWasActive) {
                    // 静音里也会被打成 pre-target（鸿蒙实测分 0.071 恒定）。若照样强制端点，会形成
                    // "打分→判非机主→重启"的循环把紧跟的机主语音切碎；短指令说完后的静音也会把
                    // 这句切掉（缺陷 #97）。静音不构成换人，交给 vadEnd / 收尾门控处理。
                    postSpeakerVadDebug("pre_target_silent", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                    return false
                }
                // 仅机主识别时同样强制端点：非机主连续说话时不切句，非机主说完机主紧接着说
                // （停顿短于 vadEnd）会把两人并成一句，整句分数被非机主稀释，机主这句被整体拒绝
                // （缺陷 #100：机主 → 非机主 → 机主，机主第二次发言丢失）。
                postSpeakerVadDebug("pre_target_endpoint", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
                Logger.d(
                    "session $sessionId speaker vad pre-target endpoint: score=$score " +
                        "threshold=${speakerVad.threshold} belowCount=$svBelowCount",
                )
                if (vadSpeechActive) {
                    vadSpeechActive = false
                    trailingSilenceMs = 0
                }
                triggerSpeakerVadEndpoint()
                return true
            }
            SpeakerTurnScoreState.DEPARTURE -> Unit
        }

        // Target confirmed earlier, consecutive low windows now: the target left and someone else
        // may already be speaking inside this utterance. Find the turn and split it instead of
        // publishing the mixed speculative text as the target's final.
        if (!finalizer.hasPendingDeparture()) {
            // 两跳低分都落在静音里：本句没有下一个说话人可切分，那只是机主停口后窗口被静音稀释
            // （鸿蒙 #98 实测 0.327 / -0.072）。据此切分会把机主句尾切掉。
            postSpeakerVadDebug("departure_silent", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
            return false
        }
        if (!vadSpeechActive) {
            postSpeakerVadDebug("below", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
            return false
        }
        val split = resolveSpeakerTurnSplit(finalizer, speakerVad)
        if (split == null && finalizer.needsMoreContext()) {
            if (svContextWaitStartedSample < 0) svContextWaitStartedSample = scheduler.totalSamples
            val waitedSamples = scheduler.totalSamples - svContextWaitStartedSample
            if (waitedSamples < minOf(scheduler.hopSamples * 2, sampleRate)) {
                Logger.metric(
                    "kind=SPEAKER_TURN sessionId=$sessionId decision=await-context " +
                        "waitedSamples=$waitedSamples reason=${finalizer.lastResolutionReason()}",
                )
                return false
            }
        }
        svContextWaitStartedSample = -1
        postSpeakerVadDebug("endpoint", score, speakerVad.threshold, scoreElapsedMs, scoreRtf)
        if (split == null) {
            // 精确定不出边界时不要放行已知混合的整句（缺陷 #87：机主刚停、非机主立刻接话，
            // 解析器给不出切点，fail-open 就把别人的话当成机主发布了）。
            // 退到保守前缀：切在最后一次确认是机主的位置，其后作为非机主重放并拒绝。
            val contained = finalizer.resolveContainment()
            if (contained != null) {
                svPendingSplit = contained
                Logger.metric(
                    "kind=SPEAKER_TURN sessionId=$sessionId decision=contain-on-departure " +
                        "cutSample=${contained.cutSample} reason=${finalizer.lastResolutionReason()}",
                )
            } else {
                // 连保守前缀都定不出来时才保持历史行为：立即端点，把泄露限制在打分延迟内。
                Logger.metric(
                    "kind=SPEAKER_TURN sessionId=$sessionId decision=fail-open-endpoint " +
                        "reason=${finalizer.lastResolutionReason()}",
                )
                postDebug("speaker turn boundary ambiguous (${finalizer.lastResolutionReason()}); keeping speculative final")
            }
        } else {
            svPendingSplit = split
            Logger.d(
                "session $sessionId speaker vad endpoint: score=$score threshold=${speakerVad.threshold} " +
                    "belowCount=$svBelowCount cutSample=${split.cutSample}",
            )
        }
        vadSpeechActive = false
        trailingSilenceMs = 0
        triggerSpeakerVadEndpoint()
        return true
    }

    /**
     * Score a short trailing slice when the utterance is finalized and split the turn if it no
     * longer belongs to the target.
     *
     * The streaming rule needs two consecutive low windows, which a trailing window diluted by the
     * owner's own tail never produces for a short interjection; the owner's final then carries the
     * next speaker's first sentence. Measured on 99 speaker-disjoint aishell3 target+other pairs
     * (default 0.35 / 1.5 s / 0.5 s / 2): of the 13 departures the streaming rule missed this
     * recovers 12, average non-target leak drops 0.37 s -> 0.19 s, and 99 owner-only control
     * sessions fire no new departure. A 0.8 s slice recovers all 13 but raises the control false
     * departure rate from 1% to 4%, so the slice is kept at 1.2 s.
     */
    private fun maybeCommitFinishDeparture() {
        if (closed.get()) return
        val config = effectiveSpeakerVad ?: return
        if (!speakerVadEnabled && (!targetSpeakerEnabled || targetEmbedding == null)) return
        val finalizer = svTurnFinalizer ?: return
        if (!finalizer.isTargetConfirmed()) return
        if (finalizer.hasPendingDeparture()) {
            // 流式分数已确认离场，但声学解析器定不出边界、还在等更多上下文，而音频到此为止
            // （换人后非机主只说了 1~2 s 正是这种）。此时退机主的保守前缀，不放行已知混合的那一句。
            containFinishDeparture(finalizer, finalizer.lastScore(), "finish-pending-departure")
            return
        }
        val target = targetEmbedding ?: return
        val verifier = ensureVerifier() ?: return
        val sliceSamples = (sampleRate.toLong() * FINISH_DEPARTURE_SLICE_MS / 1000L).toInt()
        if (sliceSamples <= 0 || finalizer.sampleCount() < sliceSamples) return
        // 端点要求保留尾部静音，所以原始尾部可能是整段静音，声纹算不出 embedding，
        // 离场检测会被静默跳过（缺陷 #87：机主刚停、非机主立刻接话就是这样漏掉的）。
        // 取"最后一段语音"结束的窗口，而不是原始尾部。
        val frameSamples = (sampleRate / 50).coerceAtLeast(1)
        val wide = speakerPcmBuffers.speakerVadTail(sliceSamples * 3)
        val tail = speechAlignedTail(wide, sliceSamples, frameSamples) ?: return
        val startedNs = System.nanoTime()
        val score = (if (targetTemplates.size > 1) {
            verifier.windowScoreAny(tail, targetTemplates)
        } else {
            verifier.windowScore(tail, target)
        }) ?: return
        val elapsedMs = (System.nanoTime() - startedNs) / 1_000_000.0
        val rtf = elapsedMs / (sliceSamples * 1000.0 / sampleRate)
        // 收尾切片只有 1.2 s，正落在实测空带那一段：机主自己的短句最低 0.525，非机主最高 0.459。
        // 所以这里按实测下沿判离场，而不是只按配置阈值；判错的代价是机主尾部被保守切点截掉，
        // 判漏的代价是把别人的话录成机主的。
        // 门限随本会话机主自己的最低确认窗下移：跨采集路径注册时机主整句只有 0.41~0.58，
        // 句尾切片 0.42~0.45 不是换人证据（2026-12-04 客户安卓 VR 语料三条全部截尾）。
        val gate = speakerFinishSliceGateScore(config.threshold, finalizer.lowestTargetScore())
        if (!finalizer.observeFinishSlice(score, gate)) {
            postSpeakerVadDebug("finish_target", score, gate, elapsedMs, rtf)
            return
        }
        syncSpeakerTurnState(finalizer)
        postSpeakerVadDebug("finish_departure", score, gate, elapsedMs, rtf)
        containFinishDeparture(finalizer, score, "finish-slice-departure")
    }

    /**
     * 收尾处先试精确定位换人点，失败再退保守前缀。
     *
     * 只走保守前缀会把机主整句截短（客户录音只剩前 6~7 字）；`resolve` 已有双窗声纹校验，
     * 这里在收尾时也给它一次机会，能把切点放到真正的换人处。
     */
    /**
     * 前缀里是否有足够时长的语音能量；静音前缀不能当作"机主干净前缀"去重解码。
     *
     * 按 20 ms 帧统计超过底线的帧数，而不是整段 RMS：客户 VR 语料开头有 0.1 s 的 −20 dBFS 按键声，
     * 整段 RMS 轻松越过 0.005，0.5 s 的"按键声 + 静音"前缀就被当成有语音拿去重解码，整句丢空。
     */
    private fun hasSpeechEnergy(
        samples: FloatArray,
        floor: Float = 0.005f,
        minSpeechMs: Int = MIN_PREFIX_SPEECH_MS,
    ): Boolean {
        if (samples.isEmpty()) return false
        val frame = (sampleRate / 50).coerceAtLeast(1)
        var voicedFrames = 0
        var offset = 0
        while (offset < samples.size) {
            val end = minOf(samples.size, offset + frame)
            var sum = 0.0
            for (i in offset until end) sum += samples[i].toDouble() * samples[i]
            if (kotlin.math.sqrt(sum / (end - offset)) >= floor) voicedFrames += 1
            offset = end
        }
        return voicedFrames * 1000L >= minSpeechMs.toLong() * 50L
    }

    private fun containFinishDeparture(
        finalizer: SpeakerTurnFinalizer,
        score: Float?,
        trigger: String,
    ) {
        val config = effectiveSpeakerVad
        val precise = if (config != null) resolveSpeakerTurnSplit(finalizer, config, atFinish = true) else null
        if (precise != null) {
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=finish-precise " +
                    "trigger=$trigger cutSample=${precise.cutSample} score=$score",
            )
            commitCleanSpeakerTurn(precise, finishTriggered = true)
            return
        }
        val split = finalizer.resolveContainment()
        if (split != null && !hasSpeechEnergy(split.processedPrefix)) {
            // 保守前缀落在语音开始之前时（实测短指令 cutSample=8000 只有 0.5 s 静音），
            // 重解码必然拿不到证据，还会把会话判错。此时不做包含，交回正常收尾门控发布，
            // 由机主相似度决定去留（缺陷 #97：机主说 OKOK 转写为空）。
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=containment-silent-prefix " +
                    "trigger=$trigger cutSample=${split.cutSample}",
            )
            return
        }
        if (split == null) {
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=finish-no-prefix " +
                    "trigger=$trigger reason=${finalizer.lastResolutionReason()}",
            )
            return
        }
        Logger.metric(
            "kind=SPEAKER_TURN sessionId=$sessionId decision=finish-contain " +
                "trigger=$trigger cutSample=${split.cutSample} score=$score",
        )
        commitCleanSpeakerTurn(split, finishTriggered = true)
    }

    private fun speakerTurnFinalizer(config: SpeakerVadConfig): SpeakerTurnFinalizer {
        svTurnFinalizer?.let { return it }
        val windowSamples = (config.winSec * sampleRate).toInt().coerceAtLeast(1)
        val hopSamples = (config.hopSec * sampleRate).toInt().coerceAtLeast(1)
        val finalizer = SpeakerTurnFinalizer(
            sampleRate, windowSamples, hopSamples, config.consecutiveBelow, UTT_MAX_SAMPLES,
        )
        svTurnFinalizer = finalizer
        svTurnBufferStartSample = publicSamplesFed
        return finalizer
    }

    private fun syncSpeakerTurnState(finalizer: SpeakerTurnFinalizer) {
        svTargetConfirmed = finalizer.isTargetConfirmed()
        svBestTargetScore = finalizer.bestTargetScore()
        // 不在这里清 svAwaitingTargetAfterDeparture：finalizer 的 targetSeen 是粘性的，
        // 切分后第一窗若含机主尾巴就会立刻"重新确认"，把待确认状态冲掉，重放段又按 0.35 放行。
        svBelowCount = finalizer.consecutiveLowScores()
        svRejectCurrentUtterance = finalizer.shouldRejectCurrent() || svAwaitingTargetAfterDeparture
        svLastScore = finalizer.lastScore()
    }

    /** Acoustic/token resolver: the Harmony path used when no speaker-turn segmenter is loaded. */
    private fun resolveSpeakerTurnSplit(
        finalizer: SpeakerTurnFinalizer,
        config: SpeakerVadConfig,
        atFinish: Boolean = false,
    ): SpeakerTurnSplit? {
        val target = targetEmbedding ?: return null
        val verifier = ensureVerifier() ?: return null
        val startedNs = System.nanoTime()
        val speculative = NativeGuard.run("speakerTurn.speculativeResult") { recognizer.getResult(stream) }
        // Stream timestamps count from the stream start; the finalizer buffer may start later.
        val bufferOffsetSec = (svTurnBufferStartSample - streamStartSample).toFloat() / sampleRate
        val timestamps = when (speculative) {
            is NativeResult.Ok -> speculative.value.timestamps.map { it - bufferOffsetSec }
            is NativeResult.Err -> emptyList()
        }
        // 边界校验用实测下沿而不是调用方阈值：本段录音里非机主窗口打 0.352，
        // 刚好越过 0.35，导致任何切点都过不了"左高右低"校验、只能退到保守前缀。
        val boundaryThreshold = speakerFinishSliceGateScore(config.threshold)
        val split = finalizer.resolve(timestamps, boundaryThreshold, { samples, _, _ ->
            if (samples.isEmpty()) null else if (targetTemplates.size > 1) {
                verifier.windowScoreAny(samples, targetTemplates)
            } else {
                verifier.windowScore(samples, target)
            }
        }, atFinish = atFinish)
        Logger.metric(
            "kind=SPEAKER_TURN sessionId=$sessionId resolver=acoustic " +
                "inferMs=${(System.nanoTime() - startedNs) / 1_000_000L} " +
                "decision=${if (split == null) "ambiguous" else "split"} " +
                "reason=${finalizer.lastResolutionReason()} ${speakerMemoTag()}",
        )
        return split
    }

    /**
     * Replace a contaminated speculative final with the target-only prefix decoded by a fresh
     * stream, then replay the untouched suffix into another fresh stream as a rejected-until-
     * reconfirmed utterance. Any failure terminates the session; a known contaminated result is
     * never used as an error fallback.
     */
    private fun commitCleanSpeakerTurn(split: SpeakerTurnSplit, finishTriggered: Boolean = false) {
        val finalizer = svTurnFinalizer ?: return
        Logger.metric(
            "kind=SPEAKER_TURN sessionId=$sessionId decision=split cutSample=${split.cutSample} " +
                "reason=${finalizer.lastResolutionReason()}",
        )
        val speculativeStream = stream
        val speculativeStreamStartSample = streamStartSample
        val bufferStartSample = svTurnBufferStartSample
        val decodeStartNs = System.nanoTime()
        // 前缀预解码可用时接着它补喂 [已预解码, 切点) 再补尾；与从头解码等价（见 SpeakerPrefixPredecoder）。
        val prepared = prefixPredecoder.take(
            bufferStartSample, split.processedPrefix, currentHotwords, PREFIX_PREDECODE_WAIT_MS,
        )
        if (prepared != null) {
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=prefix-predecoded " +
                    "samples=${prepared.sampleCount} prefixSamples=${split.processedPrefix.size} " +
                    "decodes=${prepared.decodes} waitMs=${prepared.waitMs}",
            )
        }
        val cleanR = NativeGuard.run("speakerTurn.cleanPrefixDecode") {
            val prefixStream = prepared?.stream ?: recognizer.createStream(hotwords = currentHotwords)
            stream = prefixStream
            val fed = prepared?.sampleCount ?: 0
            if (fed < split.processedPrefix.size) {
                prefixStream.acceptWaveform(
                    if (fed == 0) split.processedPrefix else split.processedPrefix.copyOfRange(fed, split.processedPrefix.size),
                    sampleRate,
                )
            }
            flushAdaptiveFinalTail(
                scope = "speaker-prefix",
                minimumPaddingMs = SPEAKER_FINAL_TAIL_MIN_PADDING_MS,
                priorDecodes = prepared?.decodes ?: 0,
            )
            prefixStream.inputFinished()
            while (recognizer.isReady(prefixStream)) recognizer.decode(prefixStream)
            recognizer.getResult(prefixStream)
        }
        val clean = when (cleanR) {
            is NativeResult.Ok -> cleanR.value
            is NativeResult.Err -> null
        }
        if (!split.prefixIsTarget && cleanR is NativeResult.Ok &&
            (clean == null || (clean.text.isEmpty() && clean.tokens.isEmpty()))
        ) {
            // 到达切分的前缀没解出任何 token：没有可拒绝的文字，直接按机主后缀继续。
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=arrival-prefix-empty " +
                    "cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()}",
            )
            // 前缀没有 final，不留端点时刻（见 MetricsCollector.onEndpointDiscarded）。
            metrics.onEndpointDiscarded()
            postEndpoint()
            NativeGuard.runQuietly("speculativeStream.release") { speculativeStream.release() }
            startSpeakerSuffixAsTarget(split, bufferStartSample, decodeStartNs)
            return
        }
        if (clean == null || (clean.text.isEmpty() && clean.tokens.isEmpty())) {
            val message = when (cleanR) {
                is NativeResult.Err -> cleanR.error.message
                is NativeResult.Ok -> "clean prefix re-decode produced no ASR evidence"
            }
            if (stream !== speculativeStream) {
                NativeGuard.runQuietly("prefixStream.release") { stream.release() }
                stream = speculativeStream
                streamStartSample = speculativeStreamStartSample
            }
            // 短指令（如 1 秒的"OKOK"）重解码前缀常常一个 token 都拿不到。如果这次切分没有
            // 切出任何后缀，说明推测结果里没有混入别人的话，就不该把整个会话判错终止；
            // 退回正常端点收尾，让推测结果走同一套机主门控（缺陷 #97：机主短指令转写为空）。
            // 重解码为空本身就说明这个切点没有语音（实测短指令切在 0.5 s 的气流上）。
            // 此时不判会话失败，退回推测结果并走同一套机主门控：非机主段仍会被相似度拒绝，
            // 机主的短指令则能正常转写（缺陷 #97）。
            if (cleanR is NativeResult.Ok) {
                Logger.metric(
                    "kind=SPEAKER_TURN sessionId=$sessionId decision=clean-prefix-empty-fallback " +
                        "cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()}",
                )
                postEndpoint()
                val fallback = NativeGuard.run("speakerVad.cleanPrefixEmptyFallback") {
                    stream.inputFinished()
                    drainDecoder(isFinal = true, postEndpointOnEndpoint = false)
                }
                if (fallback is NativeResult.Err) {
                    postError(fallback.error)
                    return
                }
                vadCarry = FloatArray(0)
                resetSpeakerVadState()
                return
            }
            postError(AsrError(AsrErrorCode.DECODE_FAILED, "speaker turn clean re-decode failed: $message"))
            close()
            return
        }

        metrics.onEndpointDetected()
        postEndpoint()
        speakerPcmBuffers.clearAll()
        speakerPcmBuffers.observe(
            split.prefix,
            captureSpeakerVad = true,
            captureFallback = targetSpeakerEnabled || speakerVadEnabled,
        )
        effectiveSpeechBuffer.reset()
        effectiveSpeechBuffer.observe(split.prefix)
        effectiveSpeechBuffer.confirmSpeech()
        if (split.prefixIsTarget) {
            svTargetConfirmed = true
            svRejectCurrentUtterance = false
        }
        val decoded = toAsrResult(clean, bufferStartSample)
        val hasEvidence = decoded.text.isNotEmpty() || decoded.tokens.isNotEmpty()
        metrics.onRawFinalReady()
        val finalResult = prepareFinal(decoded, hasEvidence, isLast = false, forceReject = !split.prefixIsTarget)
        if (finalResult != null) {
            postFinalToProcessor(finalResult, endSample = bufferStartSample + split.cutSample)
        } else {
            metrics.onEndpointDiscarded()
        }
        NativeGuard.runQuietly("speculativeStream.release") { speculativeStream.release() }
        if (!split.prefixIsTarget) {
            Logger.metric(
                "kind=SPEAKER_TURN sessionId=$sessionId decision=arrival-prefix-rejected " +
                    "decodeMs=${(System.nanoTime() - decodeStartNs) / 1_000_000L} " +
                    "prefixSamples=${split.prefix.size} suffixSamples=${split.suffix.size} " +
                    "score=${finalResult?.speakerScore ?: "none"}",
            )
            startSpeakerSuffixAsTarget(split, bufferStartSample, decodeStartNs)
            return
        }
        Logger.metric(
            "kind=SPEAKER_TURN sessionId=$sessionId decision=prefix-published " +
                "decodeMs=${(System.nanoTime() - decodeStartNs) / 1_000_000L} " +
                "prefixSamples=${split.prefix.size} suffixSamples=${split.suffix.size}",
        )

        val suffixR = NativeGuard.run("speakerTurn.suffixStream") {
            recognizer.createStream(hotwords = currentHotwords)
        }
        val prefixStream = stream
        when (suffixR) {
            is NativeResult.Ok -> stream = suffixR.value
            is NativeResult.Err -> {
                postError(suffixR.error)
                close()
                return
            }
        }
        NativeGuard.runQuietly("prefixStream.release") { prefixStream.release() }
        streamStartSample = bufferStartSample + split.cutSample
        recognizerResetGeneration.markReset()
        resetStablePrefixSchedule()
        lastPartialText = ""
        resetVadGateState()
        speakerPcmBuffers.clearAll()
        effectiveSpeechBuffer.reset()
        svTurnBufferStartSample = streamStartSample
        // The suffix is known to come after the target left. Keep it rejected until a scoring
        // window reconfirms the target; a real final score is still attempted for the record.
        svAwaitingTargetAfterDeparture = true
        svRejectCurrentUtterance = true
        // A finish-triggered split already established that the suffix is not the target. Seed the
        // fresh stream directly so shutdown performs one final decode instead of replaying the
        // real-time Speaker VAD pipeline, which could publish another endpoint mid-replay.
        if (finishTriggered) seedSpeakerSuffix(split) else replaySpeakerSuffix(split)
        postDebug(
            "speaker turn clean split: cutSample=${split.cutSample} " +
                "prefix=${split.prefix.size} suffix=${split.suffix.size}",
        )
    }

    /**
     * 到达切分之后的后缀是机主：开一条新流，状态当作一次全新进入（不带"离场后待确认"），
     * 按实时节奏重放，让流式换人检测在后缀上重新确认机主并照常发布。
     */
    private fun startSpeakerSuffixAsTarget(split: SpeakerTurnSplit, bufferStartSample: Long, decodeStartNs: Long) {
        val suffixR = NativeGuard.run("speakerTurn.arrivalSuffixStream") {
            recognizer.createStream(hotwords = currentHotwords)
        }
        val previousStream = stream
        when (suffixR) {
            is NativeResult.Ok -> stream = suffixR.value
            is NativeResult.Err -> {
                postError(suffixR.error)
                close()
                return
            }
        }
        if (previousStream !== stream) NativeGuard.runQuietly("arrivalPrefixStream.release") { previousStream.release() }
        streamStartSample = bufferStartSample + split.cutSample
        recognizerResetGeneration.markReset()
        resetStablePrefixSchedule()
        lastPartialText = ""
        resetVadGateState()
        speakerPcmBuffers.clearAll()
        effectiveSpeechBuffer.reset()
        svTurnBufferStartSample = streamStartSample
        svAwaitingTargetAfterDeparture = false
        svRejectCurrentUtterance = false
        svPrecededByRejectedUtterance = false
        replaySpeakerSuffix(split)
        postDebug(
            "speaker turn arrival split: cutSample=${split.cutSample} " +
                "prefix=${split.prefix.size} suffix=${split.suffix.size} " +
                "elapsedMs=${(System.nanoTime() - decodeStartNs) / 1_000_000L}",
        )
    }

    private fun seedSpeakerSuffix(split: SpeakerTurnSplit) {
        if (closed.get()) return
        effectiveSpeechBuffer.observe(split.suffix)
        speakerPcmBuffers.observe(
            split.suffix,
            captureSpeakerVad = true,
            captureFallback = targetSpeakerEnabled || speakerVadEnabled,
        )
        svTurnFinalizer?.accept(split.suffix, split.processedSuffix)
        val r = NativeGuard.run("speakerTurn.seedSuffix") {
            stream.acceptWaveform(split.processedSuffix, sampleRate)
        }
        if (r is NativeResult.Err) postError(r.error)
    }

    private fun replaySpeakerSuffix(split: SpeakerTurnSplit) {
        var offset = 0
        while (offset < split.suffix.size && !closed.get()) {
            var chunkSize = split.suffix.size - offset
            effectiveSpeakerVad?.let { config ->
                chunkSize = minOf(chunkSize, speakerVadScoreScheduler(config).samplesUntilNextScore())
            }
            val end = offset + chunkSize
            if (!feedChunkAndDecode(
                    split.suffix.copyOfRange(offset, end),
                    split.processedSuffix.copyOfRange(offset, end),
                    replay = true,
                )
            ) break
            offset = end
        }
    }

    private fun speakerVadScoreScheduler(config: SpeakerVadConfig): SpeakerVadScoreScheduler {
        val windowSamples = (config.winSec * sampleRate).toInt().coerceAtLeast(1)
        val hopSamples = (config.hopSec * sampleRate).toInt().coerceAtLeast(1)
        val current = svScoreScheduler
        if (current != null &&
            current.windowSamples == windowSamples &&
            current.hopSamples == hopSamples
        ) {
            return current
        }
        return SpeakerVadScoreScheduler(windowSamples, hopSamples).also { svScoreScheduler = it }
    }

    private fun postSpeakerVadDebug(
        state: String,
        score: Float,
        threshold: Float,
        inferMs: Double,
        rtf: Double,
    ) {
        val msg = String.format(
            Locale.US,
            "speaker_vad state=%s score=%.3f threshold=%.2f inferMs=%.1f rtf=%.3f confirmed=%s below=%d",
            state,
            score,
            threshold,
            inferMs,
            rtf,
            svTargetConfirmed,
            svBelowCount,
        )
        Logger.i("session $sessionId $msg")
        Logger.metric("kind=SPEAKER_VAD sessionId=$sessionId $msg")
        callbackHandler.post {
            safeCallback { callback.onDebug(msg) }
        }
    }

    private fun resetSpeakerVadState() {
        prefixPredecoder.discard()
        svScoreScheduler?.reset()
        svTurnFinalizer?.reset()
        svPendingSplit = null
        svContextWaitStartedSample = -1
        svTurnBufferStartSample = publicSamplesFed
        svTargetConfirmed = false
        svBestTargetScore = null
        svBelowCount = 0
        svRejectCurrentUtterance = svAwaitingTargetAfterDeparture
        svLastScore = null
        svHopSpeechSeen = false
    }

    // -------- callback dispatch --------

    /** decoder 线程：复核预览仍属于当前句且正式 stream 尚未出字，才作为 partial 发布。 */
    private fun publishPreview(token: Long, text: String) {
        val preview = partialPreview ?: return
        if (closed.get() || stopped.get() || !preview.isCurrent(token) || lastPartialText.isNotEmpty()) return
        preview.finishForSession()
        Logger.metric("kind=PREVIEW action=publish sessionId=$sessionId chars=${text.length}")
        postPartial(AsrResult(text = text))
    }

    private fun postPartial(result: AsrResult) {
        // Speaker VAD only corrects committed finals. Partials remain speculative; the public
        // adapter still applies the caller's enablePartialResult setting at delivery time.
        callbackHandler.post {
            metrics.onPartialDispatched()
            safeCallback { callback.onPartial(result) }
        }
    }

    /**
     * 把 ASR final 投递到 PostProcessor；处理完后由 PostProcessor 调 [dispatchFinal] 出 callback。
     * 如果 ITN / 标点都没启用，PostProcessor 的处理是 no-op，链路一致但不增加耗时。
     */
    private fun postFinalToProcessor(raw: AsrResult, endSample: Long = publicSamplesFed) {
        if (raw.text.isNotEmpty()) {
            partialPreview?.finishForSession()
            restartPrewarmer?.prepare(currentHotwords)
        } else {
            partialPreview?.stop()
        }
        ResultAudioTimeline.record(raw, endSample)
        finalCallbackOrderGate.onFinalQueued()
        postProcessor.postFinal(raw)
    }

    private fun dispatchFinal(processed: AsrResult, postProcessMs: Long) {
        // 在 postprocess 线程同步抓 metrics 快照（utterance 维度）；startupBundle 仅第一段非 null
        val bundleForThisUtterance = startupBundlePending
        startupBundlePending = null
        val utteranceMetrics = metrics.snapshotUtterance(postProcessMs, bundleForThisUtterance)
        metrics.emit(utteranceMetrics, callback, callbackHandler)

        callbackHandler.post {
            safeCallback {
                // 目标说话人门控：被判为非目标的段改派 onFinalRejected（不再触发 onFinal）。
                if (processed.isTargetSpeaker == false) {
                    callback.onFinalRejected(processed)
                } else {
                    callback.onFinal(processed)
                }
            }
        }
        if (finalCallbackOrderGate.onFinalEnqueued()) postSessionStopped()
    }

    private fun postSessionStopped() {
        callbackHandler.post {
            safeCallback { callback.onSessionStopped() }
        }
    }

    private fun postEndpoint() {
        partialPreview?.stop()
        speechBoundarySignals.endpoint()
        callbackHandler.post {
            safeCallback { callback.onEndpoint() }
        }
    }

    private fun postError(error: AsrError) {
        callbackHandler.post {
            safeCallback { callback.onError(error) }
        }
    }

    private fun postDebug(message: String) {
        callbackHandler.post {
            safeCallback { callback.onDebug(message) }
        }
    }

    /** 收尾一次性打出门控统计，供真机日志核对静音段到底省了多少 encoder 时间。 */
    private fun logEncoderIdleSummary() {
        val gate = encoderIdleGate ?: return
        gate.reset()
        Logger.metric(
            "kind=ENCODER_IDLE sessionId=$sessionId idleEntries=${gate.idleEntries} " +
                "resumes=${gate.resumes} idleMs=${gate.idleSamples * 1000L / sampleRate} " +
                "fedMs=${publicSamplesFed * 1000L / sampleRate}",
        )
    }

    private fun resetVadGateState() {
        NativeGuard.runQuietly("vad.reset(streamBoundary)") { vad?.reset() }
        vadProcessedSamples = 0
        vadLastSpeechEndSample = -1
        vadSpeechActive = false
        trailingSilenceMs = 0
        vadCarry = FloatArray(0)
        speechBoundarySignals.reset()
        vadEndpointRecheckSample = 0
        resetSpeakerVadState()
    }

    private inline fun safeCallback(block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            Logger.e("user callback threw: ${t.message}", t)
        }
    }

    private fun quitThreadsQuietly() {
        try { decoderThread.quitSafely() } catch (_: Throwable) {}
        try { callbackThread.quitSafely() } catch (_: Throwable) {}
        try { asrBackgroundThread.quitSafely() } catch (_: Throwable) {}
    }

    private companion object {
        /** long 模式禁用 Rule3 后，只在 native 内按此周期压缩稳定前缀。 */
        const val LONG_FORM_STABLE_PREFIX_INTERVAL_SEC = 60L

        /** Caller burst writes retain at most this much PCM while the decoder catches up. */
        const val PCM_PENDING_SECONDS = 10

        /** Large caller buffers are split so one reservation can never exceed the queue budget. */
        const val PCM_SUBMISSION_CHUNK_SAMPLES = 16_000

        /** Initial-silence decisions advance in fixed 20 ms slices, independent of caller chunk size. */
        const val INITIAL_DECISION_CHUNKS_PER_SECOND = 50

        /** 首次 stream 不预热；与 Harmony zhen 真机 A/B 后的默认策略一致。 */
        const val INITIAL_STREAM_WARMUP_DURATION_MS = 0

        /** 句间硬重启仍需恢复 encoder cache，避免连续短指令吞掉下一句开头。 */
        const val RESTART_STREAM_WARMUP_DURATION_MS = 800

        /** 换人切分的前缀预解码（见 [SpeakerPrefixPredecoder]）。 */
        const val PREFIX_PREDECODE_ENABLED = true

        /** 切分提交时等待前缀预解码完成的上限；超时放弃，照常从头解码（同一结果）。 */
        const val PREFIX_PREDECODE_WAIT_MS = 5_000L

        /**
         * 端点后的静音段不送 encoder，起音时回灌这么多毫秒的预滚。要盖住 silero 的起音确认
         * （minSpeechDuration 0.25 s + 32 ms 窗口）并留出 encoder 左上下文；0 = 关闭门控。
         */
        const val ENCODER_IDLE_PREROLL_MS = 1000

        /** 保持 vadBegin 强制探测的既有 500 ms 合成输入，不随手动 finish 的尾上下文调整。 */
        const val INITIAL_SILENCE_PROBE_TAIL_MS = 500

        /**
         * 手动 stop 经常正好落在语音末尾。zh-en encoder 每个 chunk 约 640 ms；补足两个完整
         * chunk，保证无论当前 chunk 相位如何都还有两次解码机会。这里是合成输入，不是墙钟等待。
         */
        const val FINAL_TAIL_SILENCE_MS = 1280

        /** Probe readiness in 20 ms slices; one decode is enough only after 320 ms right context. */
        const val FINAL_TAIL_STEP_MS = 20
        const val FINAL_TAIL_REQUIRED_DECODES = 2
        const val FINAL_TAIL_SINGLE_DECODE_MIN_PADDING_MS = 320
        const val SPEAKER_FINAL_TAIL_MIN_PADDING_MS = 800

        /** Trailing audio scored at finish to catch a departure the streaming rule diluted. */
        const val FINISH_DEPARTURE_SLICE_MS = 1_200L
        /** 保守前缀至少要有这么多 20 ms 语音帧才算"有语音"，按键声一类 0.1 s 瞬态不算。 */
        const val MIN_PREFIX_SPEECH_MS = 300

        /**
         * silero VAD 强约束：必须按窗口对齐喂入 [Vad.acceptWaveform]。
         * 16 kHz 下 512 个 sample = 32 ms。本 SDK 锁 silero，常量值与 EngineImpl 一致。
         */
        const val VAD_WINDOW_SIZE = 512

        /** utterance 缓冲上限（25s @16k）；endpoint rule3 20s 会先强制 final，此为防御性上限。 */
        const val UTT_MAX_SAMPLES = 25 * 16000

        /** 目标说话人默认阈值兜底（与 TargetSpeakerConfig.threshold 默认一致）。 */
        const val DEFAULT_TS_THRESHOLD = 0.30f
        /** 到达侧切分：切点对齐到静音谷时，前缀至少要有这么多秒语音。 */
        const val ARRIVAL_MIN_PREFIX_SPEECH_SEC = 0.3f
        /** 找不到静音谷、只能切在确认窗口起点时的前缀语音下限，防止把机主自己的慢起头切掉。 */
        const val ARRIVAL_MIN_PREFIX_SPEECH_NO_VALLEY_SEC = 1.0f

        @Suppress("unused")
        const val SESSION_ALREADY_CLOSED_CODE = AsrErrorCode.SESSION_ALREADY_CLOSED
    }
}
