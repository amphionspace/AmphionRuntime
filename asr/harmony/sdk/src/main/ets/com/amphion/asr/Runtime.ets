import { ResultAudioTimeline } from './ResultAudioTimeline';
import { PartialPreview } from './PartialPreview';
import { asrCpuProvider, snapshotAsrScheduling } from './AsrSchedulingConfig';
import {
  OfflinePunctuation,
  OfflinePunctuationConfig,
  OnlineModelConfig,
  OnlineEndpointReason,
  OnlineRecognizer,
  OnlineRecognizerConfig,
  OnlineStream,
  onlineStreamLiveCount,
  Samples,
  SileroVadConfig,
  SpeakerEmbeddingExtractor,
  SpeakerEmbeddingExtractorConfig,
  TenVadConfig,
  Vad as SherpaVad,
  VadConfig as SherpaVadConfig,
  WetextItn,
  WetextItnConfig,
  WetextItnSpan
} from 'sherpa_onnx';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import {
  isSpeakerTurnSegmentationModelLoaded,
  loadSpeakerTurnSegmentationModelAsync,
  processSpeakerTurnSegmentation,
  processSpeakerTurnSegmentationAsync,
  SpeakerTurnSegmentationSegment,
  unloadSpeakerTurnSegmentationModel
} from 'libamphion_asr.so';
import { InstalledLayout } from './AssetRegistry';
import { normalizeHotwordsForRecognizer } from './HotwordEncoderNormalizer';
import { AssetInstaller } from './AssetInstaller';
import {
  AmphionMetrics,
  AmphionMetricsKind,
  AmphionOptions,
  AsrCallback,
  AsrConfig,
  AsrError,
  AsrErrorCode,
  AsrLanguage,
  AsrResult,
  AsrTextNormalizationSpan,
  Cancellable,
  EndpointRules,
  LicenseEnforcement,
  SessionConfig,
  SpeakerVadConfig,
  TargetSpeakerConfig,
  VadConfig,
  VadModelType
} from './Types';
import { NativeAgcBackend } from './NativeAgcBackend';
import { ProcessedAudioFrame, StreamingAgcProcessor } from './StreamingAgcProcessor';
import { StreamingAgcIngress } from './StreamingAgcIngress';
import { AmphionLicenseStatus, HarmonyLicenseVerifier } from './License';
import { PreferencesClockWatermark } from './QuotaLicense';
import { InitialSilenceTracker } from './InitialSilenceTracker';
import { EffectiveSpeechBuffer } from './EffectiveSpeechBuffer';
import { SpeakerPcmBuffers } from './SpeakerPcmBuffers';
import { SpeakerWindowMemo } from './SpeakerWindowMemo';
import { SpeakerVadScoreScheduler } from './SpeakerVadScoreScheduler';
import { FinalTailFlushPlanner } from './FinalTailFlushPlanner';
import { RecognizerPoolPolicy } from './RecognizerPoolPolicy';
import {
  NativeEndpointTransition,
  NativeEndpointTransitionPolicy,
} from './NativeEndpointTransitionPolicy';
import {
  SpeakerTurnFinalizer,
  SpeakerTurnSegment,
  SpeakerTurnSplit,
  shouldRejectSpeakerVadFinal,
  speakerFinalGateScore,
  speakerFinishSliceGateScore,
  speakerSlidingWindowStarts,
  speakerStreamingConfirmCounts
} from './SpeakerTurnFinalizer';
import { speechAlignedTail } from './SpeakerTailWindow';
import { selectSpeakerScoreSamples, speakerScoreSelectionDiagnostic } from './SpeakerScoreFallback';
import { SessionCallbackGate } from './SessionCallbackGate';
import { SessionReentryQueue } from './SessionReentryQueue';
import { RuntimeReleaseGate, RuntimeSessionLease } from './RuntimeReleaseGate';
import {
  SpeakerInferenceLane,
  shouldSettleSpeakerInferenceBeforeNextSlice
} from './SpeakerInferenceLane';
import {
  HARMONY_SDK_MAJOR,
  HARMONY_SDK_RELEASE_DATE,
  HARMONY_SDK_VERSION
} from './RuntimeIdentity';
import {
  AsyncPunctuationLoad,
  AsyncRecognizerLoad,
  average,
  concatFloat32,
  cosineSimilarity,
  DoneCancellable,
  Logger,
  p95,
  PendingSpeakerFinal,
  SpeakerVadInferenceRequest,
  VadGateAdvance,
  validateSessionConfig
} from './RuntimeSupport';

// Endpoint rules decide when a final is committed, so a caller reporting "text
// only appears after half a minute" cannot be diagnosed without them. rule3 is
// the one that bounds a continuous passage: a negative length disables it, and
// then nothing cuts a long utterance until the speaker pauses.
function endpointRulesMetric(config: AsrConfig): string {
  const rules = config.endpointRules;
  return `endpoint=${config.endpoint} rule1=${rules.rule1} ` +
    `rule1SilenceSec=${rules.rule1MinTrailingSilenceSec} rule2=${rules.rule2} ` +
    `rule2SilenceSec=${rules.rule2MinTrailingSilenceSec} ` +
    `rule3UtteranceSec=${rules.rule3MinUtteranceLengthSec} ` +
    `longFormMaxUtteranceSec=${longFormMaxUtteranceSamples(rules) / ASR_SAMPLE_RATE_HZ}`;
}

/**
 * The long-form cut, clamped to what the utterance buffers can hold.
 *
 * A caller asking for more than the buffer gets the buffer's bound rather than
 * a promise the stream cannot keep; asking for less is honoured, because the
 * only thing a smaller ceiling costs is longer sentences. Below five seconds it
 * would cut mid-phrase on ordinary speech, so that is the floor.
 */
function longFormMaxUtteranceSamples(rules: EndpointRules): number {
  const requested = rules.longFormMaxUtteranceSec;
  if (!Number.isFinite(requested) || requested <= 0) return UTT_MAX_SAMPLES;
  const seconds = Math.min(Math.max(requested, 5), UTT_MAX_SAMPLES / ASR_SAMPLE_RATE_HZ);
  return Math.round(seconds * ASR_SAMPLE_RATE_HZ);
}

const ASR_SAMPLE_RATE_HZ: number = 16000;
const PCM16_BYTES_PER_SECOND: number = ASR_SAMPLE_RATE_HZ * 2;
const LONG_FORM_SOFT_WINDOW_SAMPLES: number = 5 * ASR_SAMPLE_RATE_HZ;
const LONG_FORM_SOFT_PAUSE_MIN_MS: number = 200;

/**
 * 软切段窗口起点：在硬上限前最多预留 5 秒（且不超过上限的 1/5）寻找自然停顿，
 * 防止无停顿到 25 s 硬切时恰好一刀落在词/字中间造成前瞻漏词或接缝重字。
 */
function longFormSoftUtteranceSamples(ceilingSamples: number,
  sampleRateHz: number = ASR_SAMPLE_RATE_HZ): number {
  const minFloorSamples = 5 * sampleRateHz;
  if (ceilingSamples <= minFloorSamples) return ceilingSamples;
  const windowSamples = Math.min(LONG_FORM_SOFT_WINDOW_SAMPLES, Math.floor(ceilingSamples / 5));
  return Math.max(minFloorSamples, ceilingSamples - windowSamples);
}

function shouldTriggerLongFormSoftPauseCut(
  streamSamples: number,
  ceilingSamples: number,
  hasVad: boolean,
  vadEndpointPending: boolean,
  waitingSpeakerContext: boolean,
  trailingSilenceMs: number,
): boolean {
  if (streamSamples >= ceilingSamples) return false;
  const softStartSamples = longFormSoftUtteranceSamples(ceilingSamples);
  if (streamSamples < softStartSamples) return false;
  if (!hasVad || vadEndpointPending || waitingSpeakerContext) return false;
  return trailingSilenceMs >= LONG_FORM_SOFT_PAUSE_MIN_MS;
}
const LONG_FORM_STABLE_PREFIX_INTERVAL_SEC: number = 60;
const STABLE_PREFIX_RETRY_BYTES: number = PCM16_BYTES_PER_SECOND;
// Advance armed initial-silence decisions in fixed 20 ms slices so caller chunking cannot move a deadline.
const INITIAL_DECISION_CHUNK_SAMPLES: number = ASR_SAMPLE_RATE_HZ / 50;
// ORT-format models are optimized and prepacked during Session creation. Device A/B testing showed
// that an eager silence decode adds ~93 ms to engine readiness but saves only ~9 ms on first audio.
const EAGER_WARMUP_DURATION_MS: number = 0;
// Hard cap on the per-utterance sample buffer used for speaker scoring, so a stuck utterance that
// never endpoints can't grow unbounded (Android UTT_MAX_SAMPLES).
const UTT_MAX_SAMPLES: number = 25 * ASR_SAMPLE_RATE_HZ;
// Manual stop often lands exactly at the speech tail. The zh-en encoder advances by a 64-frame
// chunk (~640 ms); padding two complete chunks guarantees two more decode opportunities regardless
// of the current chunk phase. This is synthetic input, not a 1.28-second wall-clock delay.
const FINAL_TAIL_SILENCE_MS: number = 1280;
const FINAL_TAIL_STEP_MS: number = 20;
const FINAL_TAIL_REQUIRED_DECODES: number = 2;
// lc256 needs 256 ms of right context; keep a 64 ms margin before allowing one decode.
const FINAL_TAIL_SINGLE_DECODE_MIN_PADDING_MS: number = 320;
// Fresh Speaker VAD replay streams need more right context than the live stream. Device and offline
// cut-point differentials show the police model preserves the fixed-tail tokens from 800 ms onward.
const SPEAKER_FINAL_TAIL_MIN_PADDING_MS: number = 800;
// 收尾离场切片长度（与安卓 FINISH_DEPARTURE_SLICE_MS 相同）：0.8 s 漏判更少，但机主对照误判 1% → 4%。
const FINISH_DEPARTURE_SLICE_MS: number = 1200;
const ARRIVAL_MIN_PREFIX_SPEECH_SEC: number = 0.3;
const ARRIVAL_MIN_PREFIX_SPEECH_NO_VALLEY_SEC: number = 1.0;
const SPEAKER_TURN_SEGMENTATION_MODEL: string = 'pyannote-segmentation-3.0.onnx';

// Unresolved reasons that mean "the boundary could not be placed", as opposed to "this is not a
// sequential turn at all". With a departure already confirmed by the streaming target scores, the
// conservative containment prefix applies to these; overlap and a capped buffer are excluded.
const SPEAKER_TURN_CONTAINABLE_REASONS: string[] = [
  'diarization-speaker-count:',
  'diarization-insufficient-segments',
  'diarization-turn-order:',
  'diarization-finish-turn-order:',
  'diarization-score-margin:',
  'diarization-finish-score-margin:',
  'diarization-finish-score-unavailable',
  'diarization-no-sequential-departure',
  'diarization-contiguous-boundary:',
  'diarization-boundary-before-score-transition:',
  'no-verified-boundary:',
  'no-boundary-candidates',
  'insufficient-refine-context',
  'invalid-search-range',
];


// ct-transformer only inserts punctuation, but it also re-spaces ASCII runs, so
// `2.58万` comes back as `2 . 58万` and `2026/05/15` as `2026 / 05 / 15`. Keep the
// marks it added and drop the spaces it invented; spaces already present upstream
// (ITN emits some) survive because they align. Any alignment failure keeps the
// model's own output untouched.
function dropPunctuationSpacing(before: string, after: string): string {
  let out: string = '';
  let i: number = 0;
  for (let j: number = 0; j < after.length; j++) {
    const ch: string = after.charAt(j);
    if (i < before.length && ch === before.charAt(i)) {
      out += ch;
      i++;
      continue;
    }
    if (ch === ' ') continue;
    out += ch;
  }
  return i === before.length ? out : after;
}

export class AmphionRuntime {
  private static readonly SDK_VERSION: string = HARMONY_SDK_VERSION;
  private static readonly SDK_MAJOR: number = HARMONY_SDK_MAJOR;
  private static readonly SDK_RELEASE_DATE: string = HARMONY_SDK_RELEASE_DATE;
  private static initialized: boolean = false;
  private static appContext?: Context;
  private static options: AmphionOptions = new AmphionOptions();
  private static licenseStatusHolder: AmphionLicenseStatus = AmphionLicenseStatus.notInitialized();
  private static runtimeGeneration: number = 0;
  private static initTask?: Promise<void>;
  private static nextSessionId: number = 1;
  private static asrPool: Map<AsrLanguage, OnlineRecognizer> = new Map<AsrLanguage, OnlineRecognizer>();
  // 复用兼容性必须按「该语言的池化 recognizer 实际用的配置」判定,而不是一个进程级全局配置。
  // asrPool 按语言分键,poolConfigKey 也必须按语言分键——否则多语言交替使用时,A 语言的 recognizer
  // 可能被拿 B 语言最后一次的配置误判为兼容而复用,导致 hotwords/线程数等静默用错。
  private static poolConfigKey: Map<AsrLanguage, string> = new Map<AsrLanguage, string>();
  private static recognizerLoads: Map<string, Promise<OnlineRecognizer>> =
    new Map<string, Promise<OnlineRecognizer>>();
  // Pooled speaker-embedding extractor(s), keyed by `${modelPath}|${numThreads}`. eres2net (~38 MB)
  // is expensive to load into onnxruntime (~3-4 s), so build it at most once per process and share it
  // across enrollment and every recognition session — mirrors asrPool for the recognizer.
  private static speakerExtractorPool: Map<string, SpeakerEmbeddingExtractor> = new Map<string, SpeakerEmbeddingExtractor>();
  private static speakerExtractorLoads: Map<string, Promise<SpeakerEmbeddingExtractor>> =
    new Map<string, Promise<SpeakerEmbeddingExtractor>>();
  private static speakerTurnSegmenterLoad?: Promise<void>;
  // Pooled punctuation model (ct-transformer), keyed by `${punctModel}|${numThreads}`. Rebuilt cold in
  // the AsrEngine ctor otherwise, so a verify/VAD toggle re-loads it and adds to the start freeze.
  private static punctuationPool: Map<string, OfflinePunctuation> = new Map<string, OfflinePunctuation>();

  private static punctuationLoads: Map<string, Promise<OfflinePunctuation>> =
    new Map<string, Promise<OfflinePunctuation>>();
  private static itnPool: Map<string, WetextItn> = new Map<string, WetextItn>();
  // VAD free-list, keyed by config. A SherpaVad carries cross-call state (endpoint + ring buffer),
  // so it must NOT be shared by two concurrently-active sessions — reset()/acceptWaveform from one
  // would corrupt the other's endpoint detection. But a fresh SherpaVad (silero ONNX session + a
  // multi-MB ring buffer) built per session is only reclaimed by the NAPI finalizer on GC, so under
  // sequential start/stop churn GC lags and RSS climbs. Checkout/checkin solves both: the common
  // sequential case reuses one instance (flat RSS); a rare concurrent session finds the free-list
  // empty and builds its own isolated instance. Each key maps to a list of currently-free instances.
  private static vadPool: Map<string, SherpaVad[]> = new Map<string, SherpaVad[]>();
  private static loadGeneration: number = 0;
  private static releaseGate: RuntimeReleaseGate = new RuntimeReleaseGate();

  static async init(context: Context, options?: AmphionOptions): Promise<void> {
    if (AmphionRuntime.releaseGate.isReleasePending()) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: AmphionRuntime release is pending`);
    }
    if (AmphionRuntime.initialized) {
      Logger.w('AmphionRuntime.init called more than once, ignored.');
      return;
    }
    const inFlight = AmphionRuntime.initTask;
    if (inFlight !== undefined) {
      await inFlight;
      return;
    }
    const generation = AmphionRuntime.runtimeGeneration;
    const optionsSnapshot = AmphionRuntime.snapshotOptions(options);
    const task = AmphionRuntime.initializeRuntime(context, optionsSnapshot, generation);
    AmphionRuntime.initTask = task;
    try {
      await task;
    } finally {
      if (AmphionRuntime.initTask === task) AmphionRuntime.initTask = undefined;
    }
  }

  /** 完整校验 License，但不改变 Runtime 初始化状态、模型池或全局 options。 */
  static validateLicense(context: Context, options: AmphionOptions): Promise<AmphionLicenseStatus> {
    return AmphionRuntime.evaluateLicense(context, AmphionRuntime.snapshotOptions(options));
  }

  private static async initializeRuntime(context: Context, options: AmphionOptions,
    generation: number): Promise<void> {
    Logger.setLevel(options.logLevel);
    const status = await AmphionRuntime.evaluateLicense(context, options);
    if (generation !== AmphionRuntime.runtimeGeneration) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: AmphionRuntime.init cancelled by release`);
    }
    if (!status.valid && options.licenseEnforcement === LicenseEnforcement.ENFORCE) {
      throw new Error(`code=${status.errorCode}: AmphionRuntime license check failed (${status.message}).`);
    }
    AmphionRuntime.appContext = context;
    AmphionRuntime.options = options;
    AmphionRuntime.licenseStatusHolder = status;
    AmphionRuntime.initialized = true;
    Logger.i(`AmphionRuntime Harmony init done, version=${AmphionRuntime.SDK_VERSION}, license=${status.state}`);
  }

  static preInstall(context: Context, onProgress?: (stage: string, percent: number) => void): Cancellable {
    AmphionRuntime.checkInitialized();
    const c = new DoneCancellable();
    AmphionRuntime.appContext = context;
    onProgress?.('install', 0);
    AssetInstaller.ensureInstalled(context, AsrLanguage.ZH_EN, new AsrConfig());
    AssetInstaller.ensureInstalled(context, AsrLanguage.YUE_EN, new AsrConfig());
    onProgress?.('install', 100);
    c.markDone();
    return c;
  }

  static preload(context: Context, languages: AsrLanguage[], config?: AsrConfig, onProgress?: (stage: string, percent: number) => void): Cancellable {
    AmphionRuntime.checkInitialized();
    const c = new DoneCancellable();
    AmphionRuntime.appContext = context;
    const effectiveConfig = AmphionRuntime.snapshotConfig(config);
    const languageSnapshot = languages.slice();
    onProgress?.('install', 0);
    for (let i = 0; i < languageSnapshot.length; i++) {
      if (c.isCancelled()) break;
      const language = languageSnapshot[i];
      const layout = AssetInstaller.ensureInstalled(context, language, effectiveConfig).layout;
      AmphionRuntime.getOrCreateItn(language, layout, effectiveConfig);
      onProgress?.('install', Math.round(((i + 1) / Math.max(languageSnapshot.length, 1)) * 100));
      const stage = `asr-${language}`;
      onProgress?.(stage, 0);
      const preloadRecognizer = new OnlineRecognizer(
        AmphionRuntime.buildRecognizerConfig(layout, effectiveConfig, language),
        context.resourceManager
      );
      AmphionRuntime.warmUpRecognizer(preloadRecognizer);
      AmphionRuntime.asrPool.set(language, preloadRecognizer);
      AmphionRuntime.poolConfigKey.set(language, AmphionRuntime.recognizerConfigKey(effectiveConfig));
      onProgress?.(stage, 100);
    }
    c.markDone();
    return c;
  }

  /**
   * Background preload for Harmony hosts. Native model/session construction runs in N-API async
   * work and concurrent calls for the same language/config share one in-flight load.
   */
  static async preloadAsync(
    context: Context,
    languages: AsrLanguage[],
    config?: AsrConfig,
    onProgress?: (stage: string, percent: number) => void
  ): Promise<void> {
    AmphionRuntime.checkInitialized();
    const generation = AmphionRuntime.loadGeneration;
    AmphionRuntime.appContext = context;
    const effectiveConfig = AmphionRuntime.snapshotConfig(config);
    const languageSnapshot = languages.slice();
    onProgress?.('load', 0);
    for (let i = 0; i < languageSnapshot.length; i++) {
      const language = languageSnapshot[i];
      const layout = AssetInstaller.ensureInstalled(context, language, effectiveConfig).layout;
      AmphionRuntime.getOrCreateItn(language, layout, effectiveConfig);
      const recognizerTask = AmphionRuntime.getOrCreateRecognizerAsync(
        context, language, layout, effectiveConfig);
      const punctuationTask = AmphionRuntime.timedPunctuationLoadAsync(
        context, layout, effectiveConfig);
      await recognizerTask;
      await punctuationTask;
      if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
        throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during preload`);
      }
      onProgress?.('load', Math.round(((i + 1) / Math.max(languageSnapshot.length, 1)) * 100));
    }
    if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during preload`);
    }
  }

  static create(context: Context, language: AsrLanguage, config?: AsrConfig): AsrEngine {
    AmphionRuntime.checkInitialized();
    const effectiveConfig = AmphionRuntime.snapshotConfig(config);
    const createStartMs = Date.now();
    const layoutStartMs = Date.now();
    const layout = AssetInstaller.ensureInstalled(context, language, effectiveConfig).layout;
    const assetLayoutMs = Date.now() - layoutStartMs;
    const pooled = AmphionRuntime.asrPool.get(language);
    const requestedConfigKey = AmphionRuntime.recognizerConfigKey(effectiveConfig);
    const poolAction = RecognizerPoolPolicy.decide(
      pooled === undefined ? undefined : AmphionRuntime.poolConfigKey.get(language),
      requestedConfigKey);
    const canReusePool = poolAction === RecognizerPoolPolicy.REUSE;
    const recognizerStartMs = Date.now();
    const recognizer = canReusePool ? pooled as OnlineRecognizer :
      new OnlineRecognizer(AmphionRuntime.buildRecognizerConfig(layout, effectiveConfig, language), context.resourceManager);
    let ownsRecognizer = false;
    const recognizerLoadMs = Date.now() - recognizerStartMs;
    let warmupMs = 0;
    if (!canReusePool) {
      // Keep the warmup hook for model profiles that need it. zhen currently passes zero because
      // ORT Session creation already pays the material initialization costs.
      const warmupStartMs = Date.now();
      AmphionRuntime.warmUpRecognizer(recognizer);
      warmupMs = Date.now() - warmupStartMs;
      if (poolAction === RecognizerPoolPolicy.PUBLISH) {
        AmphionRuntime.asrPool.set(language, recognizer);
        AmphionRuntime.poolConfigKey.set(language, requestedConfigKey);
      } else {
        // 与 Android 对齐：不兼容配置使用 engine-owned recognizer，不覆盖 prepareRuntime
        // 建立的默认池。engine shutdown 会在所有 session stream 关闭后释放它。
        ownsRecognizer = true;
      }
    }
    let engine: AsrEngine;
    try {
      let punctuation: OfflinePunctuation | undefined;
      const itn = AmphionRuntime.getOrCreateItn(language, layout, effectiveConfig);
      let punctuationLoadMs = 0;
      if (effectiveConfig.punctuation && layout.punctModel !== undefined) {
        const punctuationStartMs = Date.now();
        try {
          punctuation = AmphionRuntime.getOrCreatePunctuation(
            context, layout.punctModel, effectiveConfig.numThreads);
        } catch (e) {
          Logger.w(`punctuation disabled: ${e}`);
        } finally {
          punctuationLoadMs = Date.now() - punctuationStartMs;
        }
      }
      engine = new AsrEngine(
        context,
        language,
        effectiveConfig,
        layout,
        recognizer,
        ownsRecognizer,
        -1,
        punctuation,
        itn,
        punctuationLoadMs
      );
    } catch (e) {
      if (ownsRecognizer) {
        try { recognizer.close(); } catch (closeError) {
          Logger.w(`dedicated recognizer cleanup failed: ${closeError}`);
        }
      }
      throw new Error(`${e}`);
    }
    const engineReadyMs = Date.now() - createStartMs;
    engine.setEngineReadyMs(engineReadyMs);
    Logger.metric(
      `kind=LOAD language=${language} pooled=${canReusePool} assetLayoutMs=${assetLayoutMs} ` +
      `recognizerLoadMs=${recognizerLoadMs} warmupMs=${warmupMs} ` +
      `punctuationLoadMs=${engine.punctuationLoadDurationMs()} engineReadyMs=${engineReadyMs} ` +
      endpointRulesMetric(effectiveConfig)
    );
    return engine;
  }

  static async createAsync(
    context: Context,
    language: AsrLanguage,
    config?: AsrConfig
  ): Promise<AsrEngine> {
    AmphionRuntime.checkInitialized();
    const generation = AmphionRuntime.loadGeneration;
    const effectiveConfig = AmphionRuntime.snapshotConfig(config);
    const createStartMs = Date.now();
    const layoutStartMs = Date.now();
    const layout = AssetInstaller.ensureInstalled(context, language, effectiveConfig).layout;
    const assetLayoutMs = Date.now() - layoutStartMs;
    // Start the independent ASR and punctuation loads before awaiting either one. The N-API layer
    // performs native work off the ArkTS event thread; single-flight helpers prevent duplicate loads.
    const recognizerTask = AmphionRuntime.timedRecognizerLoadAsync(
      context, language, layout, effectiveConfig);
    const punctuationTask = AmphionRuntime.timedPunctuationLoadAsync(
      context, layout, effectiveConfig);
    const recognizerLoad = await recognizerTask;
    const punctuationLoad = await punctuationTask;
    let engine: AsrEngine;
    try {
      const itn = AmphionRuntime.getOrCreateItn(language, layout, effectiveConfig);
      if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
        throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during model load`);
      }
      engine = new AsrEngine(
        context,
        language,
        effectiveConfig,
        layout,
        recognizerLoad.recognizer,
        recognizerLoad.ownsRecognizer,
        -1,
        punctuationLoad.punctuation,
        itn,
        punctuationLoad.elapsedMs
      );
    } catch (e) {
      if (recognizerLoad.ownsRecognizer) {
        try { recognizerLoad.recognizer.close(); } catch (closeError) {
          Logger.w(`dedicated recognizer cleanup failed: ${closeError}`);
        }
      }
      throw new Error(`${e}`);
    }
    const engineReadyMs = Date.now() - createStartMs;
    engine.setEngineReadyMs(engineReadyMs);
    Logger.metric(
      `kind=LOAD language=${language} async=true pooled=${!recognizerLoad.ownsRecognizer} ` +
      `assetLayoutMs=${assetLayoutMs} ` +
      `recognizerReadyMs=${recognizerLoad.elapsedMs} punctuationReadyMs=${punctuationLoad.elapsedMs} ` +
      `engineReadyMs=${engineReadyMs} ` +
      endpointRulesMetric(effectiveConfig)
    );
    return engine;
  }

  // Optional one-time silence decode for model profiles where first-run latency exceeds the
  // engine-ready cost. Disabled for zhen by EAGER_WARMUP_DURATION_MS=0 after device A/B testing.
  private static warmUpRecognizer(recognizer: OnlineRecognizer): void {
    try {
      const n = Math.round(ASR_SAMPLE_RATE_HZ * EAGER_WARMUP_DURATION_MS / 1000);
      if (n <= 0) return;
      const stream = recognizer.createStream();
      try {
        const wave: Samples = { samples: new Float32Array(n), sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
        stream.acceptWaveform(wave);
        while (recognizer.isReady(stream)) recognizer.decode(stream);
        recognizer.reset(stream);
      } finally {
        stream.close();
      }
    } catch (e) {
      Logger.w(`warmUpRecognizer skipped: ${e}`);
    }
  }

  /**
   * Pooled speaker-embedding extractor. Built at most once per process and shared across enrollment
   * and every recognition session. Registration and explicit preload use this synchronous path;
   * live recognition paths use getOrCreateSpeakerExtractorAsync instead.
   * An absolute modelPath is read from the filesystem (rm=undefined); a rawfile-relative name uses
   * the resourceManager loader — same rule as SpeakerEnroller (avoids the rawfile-loader crash).
   */
  static getOrCreateSpeakerExtractor(context: Context | undefined, modelPath: string, numThreads: number): SpeakerEmbeddingExtractor {
    AmphionRuntime.checkInitialized();
    const key = `${modelPath}|${numThreads}`;
    const cached = AmphionRuntime.speakerExtractorPool.get(key);
    if (cached !== undefined) return cached;
    const cfg = new SpeakerEmbeddingExtractorConfig();
    cfg.model = modelPath;
    cfg.numThreads = numThreads;
    cfg.debug = false;
    const rm = modelPath.startsWith('/') ? undefined : context?.resourceManager;
    const extractor = new SpeakerEmbeddingExtractor(cfg, rm);
    AmphionRuntime.warmUpExtractor(extractor);
    AmphionRuntime.speakerExtractorPool.set(key, extractor);
    return extractor;
  }

  /** Load the small frame-level boundary model without duplicating ERes2Net. */
  static getOrCreateSpeakerTurnSegmenterAsync(context: Context,
    speakerModelPath: string): Promise<void> {
    AmphionRuntime.checkInitialized();
    if (isSpeakerTurnSegmentationModelLoaded()) return Promise.resolve();
    const inFlight = AmphionRuntime.speakerTurnSegmenterLoad;
    if (inFlight !== undefined) return inFlight;
    const generation = AmphionRuntime.loadGeneration;
    const separator = speakerModelPath.lastIndexOf('/');
    const parent = separator >= 0 ? speakerModelPath.substring(0, separator + 1) : '';
    const segmentationModelPath = `${parent}${SPEAKER_TURN_SEGMENTATION_MODEL}`;
    // Reading the 5.7 MB boundary model synchronously here stalls the ArkTS/UI thread after a
    // customer has already started AudioCapturer. Publish the in-flight promise first and keep both
    // the file read and native model construction off the startListening() call stack.
    const load: Promise<void> = (async (): Promise<void> => {
      let model: Uint8Array;
      if (speakerModelPath.startsWith('/')) {
        const fp = await fileIo.open(segmentationModelPath);
        try {
          const stat = await fileIo.stat(fp.fd);
          const buffer = new ArrayBuffer(stat.size);
          await fileIo.read(fp.fd, buffer);
          model = new Uint8Array(buffer);
        } finally {
          fileIo.closeSync(fp);
        }
      } else {
        model = await context.resourceManager.getRawFileContent(segmentationModelPath);
      }
      // The read is deliberately outside the UI thread and may outlive the session that requested
      // it. Never let bytes owned by an old Runtime generation start a new native load after
      // unloadModel(), release(), or a license-triggered Runtime replacement has completed.
      if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
        throw new Error(
          `code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during speaker boundary load`);
      }
      await loadSpeakerTurnSegmentationModelAsync(model);
      if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
        throw new Error(
          `code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during speaker boundary load`);
      }
    })().finally((): void => {
      if (AmphionRuntime.speakerTurnSegmenterLoad === load) {
        AmphionRuntime.speakerTurnSegmenterLoad = undefined;
      }
    });
    AmphionRuntime.speakerTurnSegmenterLoad = load;
    return load;
  }

  /**
   * True background speaker-extractor load with one in-flight task per model/config. Native model
   * construction and the one-second silence warmup both run in N-API async work, so callers can
   * continue streaming ASR audio while the final-only voiceprint path becomes ready.
   */
  static async getOrCreateSpeakerExtractorAsync(context: Context | undefined,
    modelPath: string, numThreads: number): Promise<SpeakerEmbeddingExtractor> {
    AmphionRuntime.checkInitialized();
    const key = `${modelPath}|${numThreads}`;
    const cached = AmphionRuntime.speakerExtractorPool.get(key);
    if (cached !== undefined) return cached;

    let load = AmphionRuntime.speakerExtractorLoads.get(key);
    if (load === undefined) {
      const generation = AmphionRuntime.loadGeneration;
      const cfg = new SpeakerEmbeddingExtractorConfig();
      cfg.model = modelPath;
      cfg.numThreads = numThreads;
      cfg.debug = false;
      const rm = modelPath.startsWith('/') ? undefined : context?.resourceManager;
      const newLoad = SpeakerEmbeddingExtractor.createAsync(cfg, rm, ASR_SAMPLE_RATE_HZ)
        .then((extractor: SpeakerEmbeddingExtractor): SpeakerEmbeddingExtractor => {
          if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
            extractor.close();
            throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during speaker load`);
          }
          // A synchronous registration/Speaker-VAD load may have completed while this worker was
          // running. Keep that published instance and deterministically release this late loser.
          const winner = AmphionRuntime.speakerExtractorPool.get(key);
          if (winner !== undefined) {
            extractor.close();
            return winner;
          }
          AmphionRuntime.speakerExtractorPool.set(key, extractor);
          return extractor;
        });
      AmphionRuntime.speakerExtractorLoads.set(key, newLoad);
      load = newLoad;
    }

    const activeLoad: Promise<SpeakerEmbeddingExtractor> = load;
    try {
      const extractor = await activeLoad;
      if (AmphionRuntime.speakerExtractorLoads.get(key) === activeLoad) {
        AmphionRuntime.speakerExtractorLoads.delete(key);
      }
      return extractor;
    } catch (e) {
      if (AmphionRuntime.speakerExtractorLoads.get(key) === activeLoad) {
        AmphionRuntime.speakerExtractorLoads.delete(key);
      }
      throw new Error(`speaker extractor load failed: ${e}`);
    }
  }

  // Force onnxruntime's lazy graph/weight init by computing one embedding over 1 s of silence, so the
  // first real segment during recognition doesn't pay it. Best-effort; failure never blocks.
  private static warmUpExtractor(extractor: SpeakerEmbeddingExtractor): void {
    try {
      const stream = extractor.createStream();
      try {
        const wave: Samples = {
          samples: new Float32Array(ASR_SAMPLE_RATE_HZ),
          sampleRate: ASR_SAMPLE_RATE_HZ
        } as Samples;
        stream.acceptWaveform(wave);
        extractor.compute(stream);
      } finally {
        stream.close();
      }
    } catch (e) {
      Logger.w(`warmUpExtractor skipped: ${e}`);
    }
  }

  // Pooled punctuation model. ct-transformer is a rawfile-relative asset (layout.punctModel), so the
  // resourceManager loader is correct here. Built once and shared; stateless across addPunct calls.
  static getOrCreatePunctuation(context: Context, punctModel: string, numThreads: number): OfflinePunctuation {
    const key = `${punctModel}|${numThreads}`;
    const cached = AmphionRuntime.punctuationPool.get(key);
    if (cached !== undefined) return cached;
    const pc = new OfflinePunctuationConfig();
    pc.model.ctTransformer = punctModel;
    pc.model.numThreads = numThreads;
    const punctuation = new OfflinePunctuation(pc, context.resourceManager);
    AmphionRuntime.punctuationPool.set(key, punctuation);
    return punctuation;
  }

  private static getOrCreateItn(
    language: AsrLanguage,
    layout: InstalledLayout,
    config: AsrConfig
  ): WetextItn | undefined {
    if (!config.itn || language !== AsrLanguage.ZH_EN ||
      layout.itnTagger === undefined || layout.itnVerbalizer === undefined) return undefined;
    const key = `${layout.itnTagger}|${layout.itnVerbalizer}`;
    const cached = AmphionRuntime.itnPool.get(key);
    if (cached !== undefined) return cached;
    const itnConfig = new WetextItnConfig();
    itnConfig.taggerFst = layout.itnTagger;
    itnConfig.verbalizerFst = layout.itnVerbalizer;
    const itn = new WetextItn(itnConfig);
    AmphionRuntime.itnPool.set(key, itn);
    return itn;
  }

  private static async timedRecognizerLoadAsync(
    context: Context,
    language: AsrLanguage,
    layout: InstalledLayout,
    config: AsrConfig
  ): Promise<AsyncRecognizerLoad> {
    const startedMs = Date.now();
    const configKey = AmphionRuntime.recognizerConfigKey(config);
    const cached = AmphionRuntime.asrPool.get(language);
    const poolAction = RecognizerPoolPolicy.decide(
      cached === undefined ? undefined : AmphionRuntime.poolConfigKey.get(language), configKey);
    if (poolAction === RecognizerPoolPolicy.DEDICATED) {
      const recognizer = await AmphionRuntime.createRecognizerAsync(
        context, language, layout, config);
      return new AsyncRecognizerLoad(recognizer, Date.now() - startedMs, true);
    }
    try {
      const recognizer = await AmphionRuntime.getOrCreateRecognizerAsync(
        context, language, layout, config);
      return new AsyncRecognizerLoad(recognizer, Date.now() - startedMs, false);
    } catch (e) {
      // A concurrent incompatible preload/create may have won the empty pool after the first check.
      // Preserve that winner and give this engine its own recognizer, matching Android putIfAbsent.
      const winner = AmphionRuntime.asrPool.get(language);
      if (winner === undefined || AmphionRuntime.poolConfigKey.get(language) === configKey) {
        throw new Error(`${e}`);
      }
      const recognizer = await AmphionRuntime.createRecognizerAsync(
        context, language, layout, config);
      return new AsyncRecognizerLoad(recognizer, Date.now() - startedMs, true);
    }
  }

  private static async timedPunctuationLoadAsync(
    context: Context,
    layout: InstalledLayout,
    config: AsrConfig
  ): Promise<AsyncPunctuationLoad> {
    const startedMs = Date.now();
    if (!config.punctuation || layout.punctModel === undefined) {
      return new AsyncPunctuationLoad(undefined, 0);
    }
    try {
      const punctuation = await AmphionRuntime.getOrCreatePunctuationAsync(
        context, layout.punctModel, config.numThreads);
      return new AsyncPunctuationLoad(punctuation, Date.now() - startedMs);
    } catch (e) {
      Logger.w(`punctuation disabled: ${e}`);
      return new AsyncPunctuationLoad(undefined, Date.now() - startedMs);
    }
  }

  private static async getOrCreateRecognizerAsync(
    context: Context,
    language: AsrLanguage,
    layout: InstalledLayout,
    config: AsrConfig
  ): Promise<OnlineRecognizer> {
    const configKey = AmphionRuntime.recognizerConfigKey(config);
    const cached = AmphionRuntime.asrPool.get(language);
    const poolAction = RecognizerPoolPolicy.decide(
      cached === undefined ? undefined : AmphionRuntime.poolConfigKey.get(language), configKey);
    if (poolAction === RecognizerPoolPolicy.REUSE) return cached as OnlineRecognizer;
    if (poolAction === RecognizerPoolPolicy.DEDICATED) {
      throw new Error(
        `recognizer pool for ${language} already has an incompatible config; ` +
        'call unloadModel before preloading a different config');
    }

    const loadKey = `${language}|${configKey}`;
    let load: Promise<OnlineRecognizer> | undefined =
      AmphionRuntime.recognizerLoads.get(loadKey);
    if (load === undefined) {
      const newLoad: Promise<OnlineRecognizer> = AmphionRuntime.createRecognizerAsync(
        context, language, layout, config)
        .then((recognizer: OnlineRecognizer): OnlineRecognizer => {
          const winner = AmphionRuntime.asrPool.get(language);
          if (winner === undefined) {
            AmphionRuntime.asrPool.set(language, recognizer);
            AmphionRuntime.poolConfigKey.set(language, configKey);
            return recognizer;
          }
          try { recognizer.close(); } catch (e) { Logger.w(`recognizer pool loser close failed: ${e}`); }
          if (AmphionRuntime.poolConfigKey.get(language) === configKey) return winner;
          throw new Error(`concurrent incompatible recognizer load for ${language}`);
        });
      AmphionRuntime.recognizerLoads.set(loadKey, newLoad);
      load = newLoad;
    }

    const activeLoad: Promise<OnlineRecognizer> = load;
    try {
      const recognizer = await activeLoad;
      if (AmphionRuntime.recognizerLoads.get(loadKey) === activeLoad) {
        AmphionRuntime.recognizerLoads.delete(loadKey);
      }
      return recognizer;
    } catch (e) {
      if (AmphionRuntime.recognizerLoads.get(loadKey) === activeLoad) {
        AmphionRuntime.recognizerLoads.delete(loadKey);
      }
      throw new Error(`recognizer load failed: ${e}`);
    }
  }

  private static async createRecognizerAsync(
    context: Context,
    language: AsrLanguage,
    layout: InstalledLayout,
    config: AsrConfig
  ): Promise<OnlineRecognizer> {
    const generation = AmphionRuntime.loadGeneration;
    const recognizer = await OnlineRecognizer.createAsync(
      AmphionRuntime.buildRecognizerConfig(layout, config, language),
      context.resourceManager,
      Math.round(ASR_SAMPLE_RATE_HZ * EAGER_WARMUP_DURATION_MS / 1000));
    if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
      try { recognizer.close(); } catch (e) { Logger.w(`cancelled recognizer close failed: ${e}`); }
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during recognizer load`);
    }
    return recognizer;
  }

  private static async getOrCreatePunctuationAsync(
    context: Context,
    punctModel: string,
    numThreads: number
  ): Promise<OfflinePunctuation> {
    const key = `${punctModel}|${numThreads}`;
    const cached = AmphionRuntime.punctuationPool.get(key);
    if (cached !== undefined) return cached;

    let load: Promise<OfflinePunctuation> | undefined =
      AmphionRuntime.punctuationLoads.get(key);
    if (load === undefined) {
      const generation = AmphionRuntime.loadGeneration;
      const pc = new OfflinePunctuationConfig();
      pc.model.ctTransformer = punctModel;
      pc.model.numThreads = numThreads;
      const newLoad: Promise<OfflinePunctuation> =
        OfflinePunctuation.createAsync(pc, context.resourceManager)
        .then((punctuation: OfflinePunctuation): OfflinePunctuation => {
          if (generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized) {
            try { punctuation.close(); } catch (e) {
              Logger.w(`cancelled punctuation close failed: ${e}`);
            }
            throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: runtime released during punctuation load`);
          }
          AmphionRuntime.punctuationPool.set(key, punctuation);
          return punctuation;
        });
      AmphionRuntime.punctuationLoads.set(key, newLoad);
      load = newLoad;
    }

    const activeLoad: Promise<OfflinePunctuation> = load;
    try {
      const punctuation = await activeLoad;
      if (AmphionRuntime.punctuationLoads.get(key) === activeLoad) {
        AmphionRuntime.punctuationLoads.delete(key);
      }
      return punctuation;
    } catch (e) {
      if (AmphionRuntime.punctuationLoads.get(key) === activeLoad) {
        AmphionRuntime.punctuationLoads.delete(key);
      }
      throw new Error(`punctuation load failed: ${e}`);
    }
  }

  static vadKeyFor(
    vadModel: string,
    threshold: number,
    minSpeechDurationSec: number,
    minSilenceDurationSec: number,
    maxSpeechDurationSec: number
  ): string {
    return `${vadModel}|${threshold}|${minSpeechDurationSec}|${minSilenceDurationSec}|${maxSpeechDurationSec}`;
  }

  // Acquire a VAD for a session. Reuses a free pooled instance (flat RSS under sequential churn);
  // if none is free — i.e. another session already holds the pooled one — builds a fresh isolated
  // instance so concurrent sessions never share the stateful VAD. Caller resets it; release on close.
  // vadModel is rawfile-relative, so resourceManager is correct.
  static acquireVad(
    context: Context,
    vadModel: string,
    threshold: number,
    minSpeechDurationSec: number,
    minSilenceDurationSec: number,
    maxSpeechDurationSec: number
  ): SherpaVad {
    const key = AmphionRuntime.vadKeyFor(vadModel, threshold, minSpeechDurationSec, minSilenceDurationSec, maxSpeechDurationSec);
    const free = AmphionRuntime.vadPool.get(key);
    if (free !== undefined && free.length > 0) {
      return free.pop() as SherpaVad;
    }
    const silero = new SileroVadConfig(vadModel, threshold, minSpeechDurationSec, minSilenceDurationSec, 512, maxSpeechDurationSec);
    const ten = new TenVadConfig('', 0.5, 0.25, 0.5, 256);
    const cfg = new SherpaVadConfig(silero, ten, 16000, false, 1);
    return new SherpaVad(cfg, Math.max(60, Math.ceil(maxSpeechDurationSec + 5)), context.resourceManager);
  }

  // Return a session's VAD to the free list for reuse. The caller (AsrSession.close) guards via its
  // `closed` flag + nulling this.vad, so a given instance is pushed back at most once.
  static releaseVad(key: string, vad: SherpaVad): void {
    let free = AmphionRuntime.vadPool.get(key);
    if (free === undefined) {
      free = [];
      AmphionRuntime.vadPool.set(key, free);
    }
    free.push(vad);
  }

  static version(): string { return AmphionRuntime.SDK_VERSION; }
  static licenseStatus(): AmphionLicenseStatus {
    return AmphionRuntime.licenseStatusHolder;
  }

  /**
   * Real ECDSA signature verification of a raw .lic envelope against the injected public key.
   * Returns true on an unarmed (development) build. Callers (e.g. the Dingqiao setLicense path) invoke this
   * before init() so a forged / tampered license is rejected up front rather than trusted by binding checks.
   */
  static verifyLicenseSignature(licenseText: string | undefined): Promise<boolean> {
    return HarmonyLicenseVerifier.verifySignature(licenseText, HarmonyLicenseVerifier.publicKey());
  }

  /**
   * SN 白名单校验（对齐 Android）。true = 未绑 SN 或该设备 SN 在白名单内；
   * false = license 绑了 SN 但本机 SN 缺失 / 不在白名单。
   */
  static checkDeviceBinding(licenseText: string | undefined, deviceSerial: string | undefined): Promise<boolean> {
    return HarmonyLicenseVerifier.deviceHashOk(licenseText, deviceSerial);
  }
  /**
   * 模型级卸载(两级加载的 L2)。清空所有模型池并 bump loadGeneration,使正在进行的 async 加载失效;
   * 池化的 recognizer / punctuation / speaker extractor 会显式 close；VAD 引用清空后由 NAPI
   * finalizer 回收。区别于 release() 的是本方法**保留运行时**
   * (initialized / appContext / license 不变),下次 create 只需重付模型加载,无需重建运行时。
   */
  static unloadModel(): void {
    AmphionRuntime.releaseGate.requestModelUnload((): void => AmphionRuntime.unloadModelNow());
  }

  private static unloadModelNow(): void {
    AmphionRuntime.loadGeneration += 1;
    // 显式释放 native session 内存(否则清 Map 只丢引用,native 权重要等 GC finalizer 才回收 → 内存不降)。
    // close() 幂等,native handle 的 Close() 防双重释放,与后续 GC 回收 wrapper 对象安全共存。
    AmphionRuntime.asrPool.forEach((r: OnlineRecognizer): void => {
      try { r.close(); } catch (e) { Logger.w(`recognizer close failed: ${e}`); }
    });
    AmphionRuntime.punctuationPool.forEach((p: OfflinePunctuation): void => {
      try { p.close(); } catch (e) { Logger.w(`punctuation close failed: ${e}`); }
    });
    AmphionRuntime.itnPool.forEach((itn: WetextItn): void => {
      try { itn.close(); } catch (e) { Logger.w(`ITN close failed: ${e}`); }
    });
    AmphionRuntime.speakerExtractorPool.forEach((extractor: SpeakerEmbeddingExtractor): void => {
      try { extractor.close(); } catch (e) { Logger.w(`speaker extractor close failed: ${e}`); }
    });
    AmphionRuntime.asrPool.clear();
    AmphionRuntime.recognizerLoads.clear();
    AmphionRuntime.speakerExtractorPool.clear();
    AmphionRuntime.speakerExtractorLoads.clear();
    AmphionRuntime.speakerTurnSegmenterLoad = undefined;
    unloadSpeakerTurnSegmentationModel();
    AmphionRuntime.punctuationPool.clear();
    AmphionRuntime.punctuationLoads.clear();
    AmphionRuntime.itnPool.clear();
    AmphionRuntime.vadPool.clear();
    AmphionRuntime.poolConfigKey.clear();
  }

  /** 是否有已加载的模型(任一模型池非空)。 */
  static isModelLoaded(): boolean {
    return AmphionRuntime.asrPool.size > 0 ||
      AmphionRuntime.punctuationPool.size > 0 ||
      AmphionRuntime.itnPool.size > 0 ||
      AmphionRuntime.speakerExtractorPool.size > 0 ||
      isSpeakerTurnSegmentationModelLoaded();
  }

  /** 运行时是否就绪(已 init)。 */
  static isRuntimeReady(): boolean { return AmphionRuntime.initialized; }

  static isModelPrepared(language: AsrLanguage, config?: AsrConfig): boolean {
    if (!AmphionRuntime.initialized || AmphionRuntime.asrPool.get(language) === undefined) return false;
    const effectiveConfig = AmphionRuntime.snapshotConfig(config);
    return AmphionRuntime.poolConfigKey.get(language) ===
      AmphionRuntime.recognizerConfigKey(effectiveConfig);
  }

  /**
   * 运行时级卸载(两级加载的 L1)。先卸载模型(「若没卸载模型,则模型跟随卸载」),再重置运行时状态
   * 为未初始化。native .so 由 OS 保留映射,无法在进程内真正 unload。
   */
  static release(): void {
    void AmphionRuntime.releaseAsync().catch((e: Object): void => {
      Logger.w(`AmphionRuntime release failed: ${e}`);
    });
  }

  static releaseAsync(): Promise<void> {
    return AmphionRuntime.releaseGate.requestRuntimeRelease((): void => AmphionRuntime.releaseNow());
  }

  static isReleasePending(): boolean {
    return AmphionRuntime.releaseGate.isReleasePending();
  }

  private static releaseNow(): void {
    AmphionRuntime.runtimeGeneration += 1;
    // Promise 本身不可取消；清掉 single-flight 引用允许后续 init 立即开始，旧任务会被 generation 拒绝提交。
    AmphionRuntime.initTask = undefined;
    AmphionRuntime.unloadModelNow();
    AmphionRuntime.initialized = false;
    AmphionRuntime.appContext = undefined;
    AmphionRuntime.options = new AmphionOptions();
    AmphionRuntime.licenseStatusHolder = AmphionLicenseStatus.notInitialized();
  }

  static allocateSessionId(): number { return AmphionRuntime.nextSessionId++; }

  static retainSession(): RuntimeSessionLease {
    AmphionRuntime.checkInitialized();
    const lease = AmphionRuntime.releaseGate.retainSession();
    if (lease === undefined) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: AmphionRuntime release is pending`);
    }
    return lease;
  }

  static activeOnlineStreamCount(): number { return onlineStreamLiveCount(); }

  static eagerWarmupSamples(): number {
    return Math.round(ASR_SAMPLE_RATE_HZ * EAGER_WARMUP_DURATION_MS / 1000);
  }

  static buildRecognizerConfig(
    layout: InstalledLayout,
    config: AsrConfig,
    language: AsrLanguage = AsrLanguage.ZH_EN
  ): OnlineRecognizerConfig {
    const model = new OnlineModelConfig();
    model.transducer.encoder = layout.asrEncoder;
    model.transducer.decoder = layout.asrDecoder;
    model.transducer.joiner = layout.asrJoiner;
    model.tokens = layout.asrTokens;
    model.modelType = 'zipformer2';
    model.modelingUnit = 'bbpe';
    model.bpeVocab = layout.asrBpeVocab;
    model.numThreads = config.numThreads;
    model.debug = false;
    // provider 内联配置把「跳过 prepack」下发到 native session.cc(零 C-API/ABI 改动)。
    model.provider = asrCpuProvider(config.disablePrepack, config.scheduling);

    const rc = new OnlineRecognizerConfig();
    rc.modelConfig = model;
    rc.decodingMethod = 'modified_beam_search';
    rc.maxActivePaths = 8;
    rc.enableEndpoint = config.endpoint;
    rc.rule1MinTrailingSilence = config.endpointRules.rule1 ? config.endpointRules.rule1MinTrailingSilenceSec : 100000.0;
    rc.rule2MinTrailingSilence = config.endpointRules.rule2 ? config.endpointRules.rule2MinTrailingSilenceSec : 100000.0;
    rc.rule3MinUtteranceLength = config.endpointRules.rule3MinUtteranceLengthSec;
    rc.hotwordsScore = config.hotwordsScore;
    rc.hotwordsBuf = normalizeHotwordsForRecognizer(
      config.hotwords, language === AsrLanguage.ZH_EN).join('\n');
    rc.hotwordsBufSize = rc.hotwordsBuf.length;
    return rc;
  }

  private static checkInitialized(): void {
    if (AmphionRuntime.releaseGate.isReleasePending()) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: AmphionRuntime release is pending`);
    }
    if (!AmphionRuntime.initialized) {
      throw new Error(`code=${AsrErrorCode.SDK_NOT_INITIALIZED}: AmphionRuntime.init must be called first`);
    }
  }

  // 核心鉴权(双保险,与安卓 LicenseVerifier.verify 的内联签名校验对齐):
  //  ① 同步结构校验(cert / feature / 有效期 / SN 存在性等,见 HarmonyLicenseVerifier.verify)。
  //  ② armed build(注入了公钥)且携带 license 时,核心路径再强制 ECDSA 签名校验 + SN 白名单成员判定。
  // 任一失败即 fail-closed。这样即使调用方(非交付 wrapper)未先手动跑 verifyLicenseSignature / checkDeviceBinding,
  // init(ENFORCE) 也不会接受被伪造/篡改的 license 或非白名单设备——不再依赖 wrapper 的前置门做唯一防线。
  private static snapshotOptions(source?: AmphionOptions): AmphionOptions {
    const input = source ?? new AmphionOptions();
    const snapshot = new AmphionOptions();
    snapshot.logLevel = input.logLevel;
    snapshot.license = input.license;
    snapshot.licenseAssetName = input.licenseAssetName;
    snapshot.expiryGraceDays = input.expiryGraceDays;
    snapshot.licenseEnforcement = input.licenseEnforcement;
    snapshot.deviceIdProvider = input.deviceIdProvider;
    snapshot.bundleName = input.bundleName;
    snapshot.signingCertDigest = input.signingCertDigest;
    return snapshot;
  }

  private static async evaluateLicense(context: Context,
    options: AmphionOptions): Promise<AmphionLicenseStatus> {
    const serial = options.deviceIdProvider?.getDeviceSerial(context);
    // 单次解析快速路径:结构校验 + ECDSA 验签 + SN 白名单一遍完成,替代原先 verify()+verifySignature()+
    // deviceHashOk() 对同一份 4MB payload 的 3 次重复解析(6万台白名单尤其慢)。行为/错误码/门禁顺序等价、
    // 仍 fail-closed,详见 HarmonyLicenseVerifier.evaluate。
    return await HarmonyLicenseVerifier.evaluate(
      options.license,
      options.bundleName,
      options.signingCertDigest,
      serial,
      HarmonyLicenseVerifier.publicKey(),
      AmphionRuntime.SDK_MAJOR,
      AmphionRuntime.SDK_RELEASE_DATE,
      undefined,
      new PreferencesClockWatermark(context)
    );
  }

  // Async model construction must not observe caller mutations half-way through a load. Keep a
  // field-level snapshot rather than retaining the public, mutable config and its nested objects.
  private static snapshotConfig(config?: AsrConfig): AsrConfig {
    const source = config ?? new AsrConfig();
    const snapshot = new AsrConfig();
    snapshot.numThreads = source.numThreads;
    snapshot.punctuation = source.punctuation;
    snapshot.itn = source.itn;
    snapshot.vad = source.vad;
    snapshot.endpoint = source.endpoint;
    snapshot.disablePrepack = source.disablePrepack;
    snapshot.scheduling = snapshotAsrScheduling(source.scheduling);
    snapshot.hotwords = source.hotwords.slice();
    snapshot.hotwordsScore = source.hotwordsScore;

    const vad = new VadConfig();
    vad.modelType = source.vadConfig.modelType;
    vad.threshold = source.vadConfig.threshold;
    vad.minSilenceDurationSec = source.vadConfig.minSilenceDurationSec;
    vad.minSpeechDurationSec = source.vadConfig.minSpeechDurationSec;
    vad.maxSpeechDurationSec = source.vadConfig.maxSpeechDurationSec;
    vad.activeEndpointSilenceMs = source.vadConfig.activeEndpointSilenceMs;
    snapshot.vadConfig = vad;

    const endpoint = new EndpointRules();
    endpoint.rule1 = source.endpointRules.rule1;
    endpoint.rule1MinTrailingSilenceSec = source.endpointRules.rule1MinTrailingSilenceSec;
    endpoint.rule2 = source.endpointRules.rule2;
    endpoint.rule2MinTrailingSilenceSec = source.endpointRules.rule2MinTrailingSilenceSec;
    endpoint.rule3MinUtteranceLengthSec = source.endpointRules.rule3MinUtteranceLengthSec;
    snapshot.endpointRules = endpoint;

    const sourceTarget = source.targetSpeaker;
    if (sourceTarget !== undefined) {
      const target = new TargetSpeakerConfig();
      target.modelPath = sourceTarget.modelPath;
      target.threshold = sourceTarget.threshold;
      target.winSec = sourceTarget.winSec;
      target.hopSec = sourceTarget.hopSec;
      target.minSegSec = sourceTarget.minSegSec;
      target.preload = sourceTarget.preload;
      target.deferLoad = sourceTarget.deferLoad;
      target.enabledByDefault = sourceTarget.enabledByDefault;
      target.numThreads = sourceTarget.numThreads;
      const sourceSpeakerVad = sourceTarget.speakerVad;
      if (sourceSpeakerVad !== undefined) {
        const speakerVad = new SpeakerVadConfig();
        speakerVad.threshold = sourceSpeakerVad.threshold;
        speakerVad.winSec = sourceSpeakerVad.winSec;
        speakerVad.hopSec = sourceSpeakerVad.hopSec;
        speakerVad.consecutiveBelow = sourceSpeakerVad.consecutiveBelow;
        speakerVad.enabledByDefault = sourceSpeakerVad.enabledByDefault;
        target.speakerVad = speakerVad;
      }
      snapshot.targetSpeaker = target;
    }
    return snapshot;
  }

  private static recognizerConfigKey(config: AsrConfig): string {
    return [
      `${config.numThreads}`,
      `${config.endpoint}`,
      `${config.endpointRules.rule1}`,
      `${config.endpointRules.rule2}`,
      `${config.endpointRules.rule1MinTrailingSilenceSec}`,
      `${config.endpointRules.rule2MinTrailingSilenceSec}`,
      `${config.endpointRules.rule3MinUtteranceLengthSec}`,
      `${config.hotwordsScore}`,
      asrCpuProvider(config.disablePrepack, config.scheduling),
      config.hotwords.join('\n')
    ].join('|');
  }
}

export class AsrEngine {
  private context: Context;
  private language: AsrLanguage;
  private config: AsrConfig;
  private layout: InstalledLayout;
  private recognizer: OnlineRecognizer;
  private punctuation?: OfflinePunctuation;
  private itn?: WetextItn;
  private targetExtractor?: SpeakerEmbeddingExtractor;
  private closed: boolean = false;
  private sessions: AsrSession[] = [];
  private ownsRecognizer: boolean = true;
  private openSessionStreams: number = 0;
  private ownedRecognizerClosed: boolean = false;
  private engineReadyMs: number = -1;
  private punctuationLoadMs: number = 0;

  constructor(
    context: Context,
    language: AsrLanguage,
    config: AsrConfig,
    layout: InstalledLayout,
    recognizer: OnlineRecognizer,
    ownsRecognizer: boolean,
    engineReadyMs: number,
    punctuation?: OfflinePunctuation,
    itn?: WetextItn,
    punctuationLoadMs: number = 0
  ) {
    this.context = context;
    this.language = language;
    this.config = config;
    this.layout = layout;
    this.recognizer = recognizer;
    this.ownsRecognizer = ownsRecognizer;
    this.engineReadyMs = engineReadyMs;
    this.punctuation = punctuation;
    this.itn = itn;
    this.punctuationLoadMs = punctuationLoadMs;
    if (config.targetSpeaker !== undefined && config.targetSpeaker.preload &&
      !config.targetSpeaker.deferLoad) {
      this.targetExtractor = this.createSpeakerExtractor(config.targetSpeaker);
    }
  }

  newSession(callback: AsrCallback, sessionConfig: SessionConfig = new SessionConfig()): AsrSession {
    if (this.closed) throw new Error('AsrEngine is closed');
    validateSessionConfig(sessionConfig);
    if (this.config.targetSpeaker !== undefined && this.targetExtractor === undefined &&
      !this.config.targetSpeaker.deferLoad) {
      this.targetExtractor = this.createSpeakerExtractor(this.config.targetSpeaker);
    }
    const lease = AmphionRuntime.retainSession();
    this.openSessionStreams += 1;
    let session: AsrSession;
    let stream: OnlineStream | undefined;
    try {
      stream = this.recognizer.createStream();
      session = new AsrSession(
        AmphionRuntime.allocateSessionId(),
        this.context,
        this.language,
        this.config,
        this.layout,
        this.recognizer,
        stream,
        lease,
        this.punctuation,
        this.itn,
        this.targetExtractor,
        sessionConfig,
        callback,
        this.engineReadyMs,
        (): void => { this.onSessionStreamReleased(); }
      );
    } catch (e) {
      if (stream === undefined) {
        this.openSessionStreams = Math.max(0, this.openSessionStreams - 1);
        lease.release();
      } else {
        const createdStream = stream;
        if (!lease.releaseAfterClose((): void => {
          createdStream.close();
          this.onSessionStreamReleased();
        })) {
          Logger.w('session construction failed and stream close failed; Runtime lease retained');
        }
      }
      this.closeOwnedRecognizerWhenIdle();
      if (e instanceof Error) throw e;
      throw new Error(`${e}`);
    }
    if (this.closed) {
      session.close();
      throw new Error('AsrEngine closed during session creation');
    }
    const targetConfig = this.config.targetSpeaker;
    if (targetConfig !== undefined && targetConfig.deferLoad && targetConfig.enabledByDefault) {
      session.setTargetSpeakerEnabled(true);
    }
    this.sessions.push(session);
    return session;
  }

  isClosed(): boolean { return this.closed; }
  isPunctuationLoaded(): boolean { return this.punctuation !== undefined; }
  setEngineReadyMs(value: number): void { this.engineReadyMs = value; }
  punctuationLoadDurationMs(): number { return this.punctuationLoadMs; }
  /**
   * Reconfigures capability state that is consumed only by future AsrSession instances. The
   * OnlineRecognizer and any already-created session retain their original immutable inputs.
   */
  reconfigureTargetSpeaker(config: TargetSpeakerConfig | undefined): void {
    if (this.closed) throw new Error('AsrEngine is closed');
    const nextConfig = new AsrConfig();
    nextConfig.numThreads = this.config.numThreads;
    nextConfig.punctuation = this.config.punctuation;
    nextConfig.itn = this.config.itn;
    nextConfig.vad = this.config.vad;
    nextConfig.endpoint = this.config.endpoint;
    nextConfig.disablePrepack = this.config.disablePrepack;
    nextConfig.scheduling = snapshotAsrScheduling(this.config.scheduling);
    nextConfig.hotwords = this.config.hotwords.slice();
    nextConfig.hotwordsScore = this.config.hotwordsScore;
    const vad = new VadConfig();
    vad.modelType = this.config.vadConfig.modelType;
    vad.threshold = this.config.vadConfig.threshold;
    vad.minSilenceDurationSec = this.config.vadConfig.minSilenceDurationSec;
    vad.minSpeechDurationSec = this.config.vadConfig.minSpeechDurationSec;
    vad.maxSpeechDurationSec = this.config.vadConfig.maxSpeechDurationSec;
    vad.activeEndpointSilenceMs = this.config.vadConfig.activeEndpointSilenceMs;
    nextConfig.vadConfig = vad;
    const endpoint = new EndpointRules();
    endpoint.rule1 = this.config.endpointRules.rule1;
    endpoint.rule1MinTrailingSilenceSec = this.config.endpointRules.rule1MinTrailingSilenceSec;
    endpoint.rule2 = this.config.endpointRules.rule2;
    endpoint.rule2MinTrailingSilenceSec = this.config.endpointRules.rule2MinTrailingSilenceSec;
    endpoint.rule3MinUtteranceLengthSec =
      this.config.endpointRules.rule3MinUtteranceLengthSec;
    nextConfig.endpointRules = endpoint;
    let snapshot: TargetSpeakerConfig | undefined;
    if (config !== undefined) {
      snapshot = new TargetSpeakerConfig();
      snapshot.modelPath = config.modelPath;
      snapshot.threshold = config.threshold;
      snapshot.winSec = config.winSec;
      snapshot.hopSec = config.hopSec;
      snapshot.minSegSec = config.minSegSec;
      snapshot.preload = config.preload;
      snapshot.deferLoad = config.deferLoad;
      snapshot.enabledByDefault = config.enabledByDefault;
      snapshot.numThreads = config.numThreads;
      if (config.speakerVad !== undefined) {
        const speakerVad = new SpeakerVadConfig();
        speakerVad.threshold = config.speakerVad.threshold;
        speakerVad.winSec = config.speakerVad.winSec;
        speakerVad.hopSec = config.speakerVad.hopSec;
        speakerVad.consecutiveBelow = config.speakerVad.consecutiveBelow;
        speakerVad.enabledByDefault = config.speakerVad.enabledByDefault;
        snapshot.speakerVad = speakerVad;
      }
    }
    nextConfig.targetSpeaker = snapshot;
    // AsrSession retains the config object it was created with. Replace rather than mutate it so a
    // callback-reentrant next session cannot alter the capability state of the old session tail.
    this.config = nextConfig;
    this.targetExtractor = undefined;
    if (snapshot !== undefined && snapshot.preload && !snapshot.deferLoad) {
      this.targetExtractor = this.createSpeakerExtractor(snapshot);
    }
  }
  close(): void {
    if (this.closed) return;
    this.closed = true;
    for (let i = 0; i < this.sessions.length; i++) {
      this.sessions[i].close();
    }
    this.sessions = [];
    this.closeOwnedRecognizerWhenIdle();
  }

  private onSessionStreamReleased(): void {
    this.openSessionStreams = Math.max(0, this.openSessionStreams - 1);
    this.closeOwnedRecognizerWhenIdle();
  }

  private closeOwnedRecognizerWhenIdle(): void {
    if (!this.closed || !this.ownsRecognizer || this.ownedRecognizerClosed ||
      this.openSessionStreams > 0) return;
    this.ownedRecognizerClosed = true;
    try {
      this.recognizer.close();
      Logger.d('dedicated Harmony recognizer closed');
    } catch (e) {
      Logger.w(`dedicated recognizer close failed: ${e}`);
    }
  }

  private createSpeakerExtractor(config: TargetSpeakerConfig): SpeakerEmbeddingExtractor {
    // Reuse the pooled, pre-warmed extractor (populated at registration / preload) so recognition
    // start never blocks on the ~38 MB eres2net load. The rawfile-vs-filesystem loader choice
    // (the crash fix: absolute path must NOT get a resourceManager) lives in getOrCreateSpeakerExtractor.
    return AmphionRuntime.getOrCreateSpeakerExtractor(this.context, config.modelPath, config.numThreads);
  }
}

export class AsrSession {
  private sessionId: number;
  private context: Context;
  private language: AsrLanguage;
  private config: AsrConfig;
  private layout: InstalledLayout;
  private recognizer: OnlineRecognizer;
  private stream: OnlineStream;
  private punctuation?: OfflinePunctuation;
  private itn?: WetextItn;
  private vad?: SherpaVad;
  private vadKey: string = '';
  private vadWindowSize: number = 512;
  private targetExtractor?: SpeakerEmbeddingExtractor;
  private targetExtractorLoad?: Promise<SpeakerEmbeddingExtractor>;
  private speakerTurnSegmenterLoad?: Promise<void>;
  private speakerTurnSegmenterUnavailable: boolean = false;
  private speakerWindowMemo: SpeakerWindowMemo = new SpeakerWindowMemo(256);
  private targetSpeaker?: Float32Array;
  private targetSpeakerTemplates: Float32Array[] = [];
  // 只供 final 打分的多尺度模板（整文件 + 2 s 分段，缺陷 #97 第二轮）。为空时 final 退回
  // targetSpeakerTemplates。流式 hop、边界校验永远不用它：短对短匹配会抬高非机主短窗。
  private targetSpeakerFinalTemplates: Float32Array[] = [];
  private targetSpeakerEnabled: boolean = false;
  private speakerVadEnabled: boolean = false;
  private lastSpeakerVadScore?: number;
  // VAD gate state (Android-aligned): VAD only gates / drives an early active endpoint while PCM is
  // fed to the recognizer in full so partial results stay real-time.
  private vadSpeechActive: boolean = false;
  private trailingSilenceMs: number = 0;
  private vadCarry: Float32Array = new Float32Array(0);
  private vadProcessedSamples: number = 0;
  private vadLastSpeechEndSample: number = -1;
  private lastDecodeStartedAtMs: number = -1;
  private lastDecodeFinishedAtMs: number = -1;
  private initialSilenceTracker: InitialSilenceTracker = new InitialSilenceTracker(0, ASR_SAMPLE_RATE_HZ);
  // Speaker-VAD sliding-window state (Android-aligned two-phase: confirm target -> detect departure).
  private svScoreScheduler?: SpeakerVadScoreScheduler;
  private svTargetConfirmed: boolean = false;
  private svBelowCount: number = 0;
  private svRejectCurrentUtterance: boolean = false;
  private svAwaitingTargetAfterDeparture: boolean = false;
  /** 本会话是否已经发布过一条机主 final，见 speakerStreamingConfirmCounts（缺陷 #87）。 */
  private svTargetPublishedInSession: boolean = false;
  private svPrecededByRejectedUtterance: boolean = false;
  private svBestTargetScore?: number;
  private svTurnFinalizer?: SpeakerTurnFinalizer;
  private svPendingSplit?: SpeakerTurnSplit;
  private svCleanPrefixSpeakerScore?: number;
  private svSpeakerScorePrepared: boolean = false;
  private svPreparedPrefixStream?: OnlineStream;
  private svPreparedPrefixSamples: number = 0;
  private svPreparedPrefixDecodeMs: number = 0;
  private svPreparedPrefixTask?: Promise<void>;
  private svInFlightPrefixTasks: Promise<void>[] = [];
  /**
   * 切分已决定后禁止再给预解码前缀流挂扩展任务。M5 崩溃（2026-12-03 Mate 80 三次复现）：声学解析器每轮打分前
   * 把扩展挂在 pending 的预解码任务后面，commitCleanSpeakerTurnAsync 只 await 一次就拿流去解码，同一 tick 里
   * 延迟扩展先续行再起一个 decodeAsync，两个 NAPI AsyncWorker 并发 DecodeOnlineStream 同一条流 → SIGSEGV。
   */
  private svPrefixExtensionFrozen: boolean = false;
  private svPreparedPrefixGeneration: number = 0;
  private svPrefixPreparationPending: number = 0;
  // 整句 final 分数的投机预算。VAD 一判出语音结束，就对"截到语音结束"的回退 PCM 起一次嵌入，
  // 让 vadEnd 的等待空档吃掉这次推理（手机 80 实测它占 endpoint→final 的几乎全部）。端点时
  // 只有 (缓冲代、语音结束样本、有界长度、lane generation) 与重新计算的结果完全一致才消费，
  // 否则按原路径现算：投机只能改变分数何时算好，不能改变发布的是哪个分数。
  private svSpeculativeScoreTask?: Promise<number | undefined>;
  private svSpeculativeScoreEpoch: number = -1;
  private svSpeculativeScoreLength: number = -1;
  private svSpeculativeScoreGeneration: number = 0;
  private svSpeculativeSpeechEndSample: number = -1;
  private svSpeculativeScorePending: number = 0;
  private svContextWaitStartedSample: number = -1;
  private svTurnFailOpen: boolean = false;
  private speakerInferenceLane: SpeakerInferenceLane = new SpeakerInferenceLane();
  private svInferenceLoopActive: boolean = false;
  private svQueuedInferences: SpeakerVadInferenceRequest[] = [];
  // The scheduler clock may start later than PCM capture (vadBegin / live enable).
  private svDeferredQuietEnd?: number;
  private svDeferredQuietPcmEnd: number = 0;
  private svSilentDeparturePending: boolean = false;
  private svEndpointReady: boolean = false;
  private pendingVadStopAtEndpoint: boolean = false;
  private vadEndpointPending: boolean = false;
  private vadEndpointRecheckSample: number = 0;
  private pendingNativeEndpointTransition?: NativeEndpointTransition;
  private endpointAtMs: number = -1;
  private callback: AsrCallback;
  private callbackGate: SessionCallbackGate = new SessionCallbackGate();
  private reentryQueue: SessionReentryQueue = new SessionReentryQueue();
  private streamCallDepth: number = 0;
  private speculativeTimestampsSnapshot: number[] = [];
  private streamReleased: boolean = false;
  private pcmFloatScratch: Float32Array = new Float32Array(0);
  private lastPartialText: string = '';
  private pcmBytesAccepted: number = 0;
  private totalPcmBytes: number = 0;
  // Session-global origin of the current native stream. Only caller PCM advances this clock;
  // synthetic finish padding and internal replay are deliberately excluded.
  private streamStartSample: number = 0;
  private publicSamplesFed: number = 0;
  private stablePrefixPcmBytes: number = 0;
  private nextStablePrefixCheckBytes: number = Number.MAX_SAFE_INTEGER;
  private utteranceIndex: number = 0;
  private recognizerResetGeneration: number = 0;
  private streamGeneration: number = 1;
  private utteranceStartMs: number = Date.now();
  private firstPcmMs: number = -1;
  private firstPartialLatencyMs: number = -1;
  private rtfValues: number[] = [];
  private speakerPcmBuffers: SpeakerPcmBuffers = new SpeakerPcmBuffers(UTT_MAX_SAMPLES);
  private effectiveSpeechBuffer: EffectiveSpeechBuffer =
    new EffectiveSpeechBuffer(ASR_SAMPLE_RATE_HZ, UTT_MAX_SAMPLES);
  private agcIngress: StreamingAgcIngress;
  private engineReadyMs: number = -1;
  private stoppedNotified: boolean = false;
  private stopNotificationPending: boolean = false;
  /** 首字预览；未启用 VAD 或会话关闭预览时为 undefined。见 PartialPreview。 */
  private partialPreview: PartialPreview | undefined = undefined;
  private pendingSpeakerFinals: PendingSpeakerFinal[] = [];
  private sessionConfig: SessionConfig;
  private runtimeLease: RuntimeSessionLease;
  private onStreamReleased: () => void;
  private publicOperationTail: Promise<void> = Promise.resolve();

  constructor(sessionId: number, context: Context, language: AsrLanguage, config: AsrConfig,
    layout: InstalledLayout, recognizer: OnlineRecognizer, stream: OnlineStream,
    runtimeLease: RuntimeSessionLease,
    punctuation: OfflinePunctuation | undefined, itn: WetextItn | undefined,
    targetExtractor: SpeakerEmbeddingExtractor | undefined, sessionConfig: SessionConfig,
    callback: AsrCallback, engineReadyMs: number, onStreamReleased: () => void) {
    this.sessionId = sessionId;
    this.context = context;
    this.language = language;
    this.config = config;
    this.layout = layout;
    this.recognizer = recognizer;
    this.stream = stream;
    this.runtimeLease = runtimeLease;
    this.punctuation = punctuation;
    this.itn = itn;
    this.targetExtractor = targetExtractor;
    this.sessionConfig = sessionConfig;
    this.targetSpeakerEnabled = config.targetSpeaker?.enabledByDefault ?? false;
    this.speakerVadEnabled = this.effectiveSpeakerVad()?.enabledByDefault ?? false;
    this.callback = callback;
    this.engineReadyMs = engineReadyMs;
    this.onStreamReleased = onStreamReleased;
    this.agcIngress = new StreamingAgcIngress(new StreamingAgcProcessor(
      ASR_SAMPLE_RATE_HZ,
      (): NativeAgcBackend => new NativeAgcBackend(ASR_SAMPLE_RATE_HZ)));
    this.resetStablePrefixSchedule();
    const initialSilenceTimeoutMs = sessionConfig.initialSilenceTimeoutMs ?? 0;
    const requestedConfirmationGraceMs = sessionConfig.initialSilenceConfirmationGraceMs ?? 0;
    const maxConfirmationGraceMs = config.targetSpeaker === undefined ? 0 :
      Math.max(0, Math.round(config.targetSpeaker.minSegSec * 1000));
    const initialSilenceConfirmationGraceMs = Math.min(
      requestedConfirmationGraceMs, maxConfirmationGraceMs);
    this.initialSilenceTracker = new InitialSilenceTracker(
      initialSilenceTimeoutMs, ASR_SAMPLE_RATE_HZ, initialSilenceConfirmationGraceMs);
    try {
      if (config.vad) {
        this.vad = this.createVad();
        if (sessionConfig.partialPreview !== false) {
          this.partialPreview = new PartialPreview(recognizer, ASR_SAMPLE_RATE_HZ, sessionId,
            (token: number, text: string): void => this.publishPreview(token, text),
            (): void => this.onPreviewSettled());
        }
      }
      if (this.speakerVadEnabled) this.ensureSpeakerTurnSegmenterLoad();
      // Per session, not per load: a resident engine skips createEngine entirely,
      // so a kind=LOAD echo is missing from exactly the sessions a caller reports
      // against. These knobs decide when a final is committed, which is what a
      // report of "text only appears after half a minute" turns on.
      Logger.metric(`kind=SESSION_CONFIG sessionId=${this.sessionId} ` +
        `language=${this.language} vad=${config.vad} ` +
        `vadActiveEndpointSilenceMs=${config.vadConfig.activeEndpointSilenceMs} ` +
        endpointRulesMetric(config));
      // 预热已前移到 recognizer 创建处一次性完成(见 AmphionRuntime.warmUpRecognizer),
      // 这里不再每次 startListening 都跑 encoder,避免每次点"开始识别"卡 3~4 秒。
      this.callbackGate.invoke((): void => { this.callback.onSessionStarted?.(); });
    } catch (e) {
      if (this.vad !== undefined) {
        AmphionRuntime.releaseVad(this.vadKey, this.vad);
        this.vad = undefined;
      }
      if (e instanceof Error) throw e;
      throw new Error(`${e}`);
    }
  }

  acceptPcmShort(samples: Int16Array): void {
    if (this.callbackGate.isClosed()) return;
    const reentrant = this.shouldDeferSessionOperation();
    let converted: Float32Array;
    if (reentrant) {
      // Never overwrite the scratch buffer still owned by the outer acceptPcmShort call.
      converted = new Float32Array(samples.length);
    } else {
      if (this.pcmFloatScratch.length !== samples.length) {
        this.pcmFloatScratch = new Float32Array(samples.length);
      }
      converted = this.pcmFloatScratch;
    }
    for (let i = 0; i < samples.length; i++) converted[i] = samples[i] / 32768.0;
    this.acceptPcmFloat(converted);
  }

  acceptPcmBytes(bytes: ArrayBuffer): void {
    if (bytes.byteLength % 2 !== 0) {
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(
          AsrErrorCode.INVALID_ARGUMENT, 'PCM byte length must be even for int16 samples'));
      });
      return;
    }
    this.acceptPcmShort(new Int16Array(bytes));
  }

  async acceptPcmBytesAsync(bytes: ArrayBuffer): Promise<void> {
    if (bytes.byteLength % 2 !== 0) {
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(
          AsrErrorCode.INVALID_ARGUMENT, 'PCM byte length must be even for int16 samples'));
      });
      return;
    }
    const pcm = new Int16Array(bytes);
    const samples = new Float32Array(pcm.length);
    for (let i = 0; i < pcm.length; i++) samples[i] = pcm[i] / 32768.0;
    await this.acceptPcmFloatAsync(samples);
  }

  acceptPcmFloat(samples: Float32Array): void {
    if (this.callbackGate.isClosed() || samples.length === 0) return;
    if (this.shouldDeferSessionOperation()) {
      this.reentryQueue.enqueueAudio(samples);
      return;
    }
    const owned = samples.slice();
    this.schedulePublicOperation(async (): Promise<void> => {
      await this.acceptPcmFloatNowAsync(owned);
    });
  }

  async acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    if (this.callbackGate.isClosed() || samples.length === 0) return;
    const owned = samples.slice();
    await this.schedulePublicOperation(async (): Promise<void> => {
      await this.acceptPcmFloatNowAsync(owned);
    });
  }

  private acceptPcmFloatNow(samples: Float32Array): void {
    if (this.isInputTerminated() || samples.length === 0) return;
    if (this.firstPcmMs < 0) this.firstPcmMs = Date.now();
    this.pcmBytesAccepted += samples.length * 2;
    this.totalPcmBytes += samples.length * 2;
    this.streamCallDepth += 1;
    try {
      this.agcIngress.accept(samples, (frame: ProcessedAudioFrame): void => {
        this.feedAndDecode(frame);
      });
    } catch (e) {
      logAcceptFailure('acceptPcmFloatNow', e);
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `${e}`));
      });
    } finally {
      this.streamCallDepth -= 1;
      this.drainReentryQueue();
      this.releaseStreamIfClosed();
    }
  }

  private async acceptPcmFloatNowAsync(samples: Float32Array): Promise<void> {
    if (this.isInputTerminated() || samples.length === 0) return;
    if (this.firstPcmMs < 0) this.firstPcmMs = Date.now();
    this.pcmBytesAccepted += samples.length * 2;
    this.totalPcmBytes += samples.length * 2;
    this.streamCallDepth += 1;
    try {
      await this.agcIngress.acceptAsync(samples, async (frame: ProcessedAudioFrame): Promise<void> => {
        await this.feedAndDecodeAsync(frame);
      });
    } catch (e) {
      logAcceptFailure('acceptPcmFloatNowAsync', e);
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `${e}`));
      });
    } finally {
      this.streamCallDepth -= 1;
      await this.drainReentryQueueAsync();
      this.releaseStreamIfClosed();
    }
  }

  stop(): void {
    if (this.callbackGate.isClosed()) return;
    if (this.shouldDeferSessionOperation()) {
      this.reentryQueue.enqueueStop();
      return;
    }
    this.schedulePublicOperation(async (): Promise<void> => {
      await this.stopNowAsync();
    });
  }

  requestStopFromCallback(): boolean {
    if (this.callbackGate.isClosed() || !this.callbackGate.isInvoking()) return false;
    this.reentryQueue.enqueueStop();
    return true;
  }

  async stopAsync(): Promise<void> {
    if (this.callbackGate.isClosed()) return;
    await this.schedulePublicOperation(async (): Promise<void> => {
      await this.stopNowAsync();
    });
  }

  private schedulePublicOperation(operation: () => Promise<void>): Promise<void> {
    const task = this.publicOperationTail.then(async (): Promise<void> => {
      if (this.callbackGate.isClosed()) return;
      await operation();
    });
    this.publicOperationTail = task.catch((e: Object): void => {
      if (this.callbackGate.isClosed()) return;
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `${e}`));
      });
    });
    return task;
  }

  private stopNow(): void {
    if (this.isInputTerminated()) return;
    this.partialPreview?.stop();
    if ((this.partialPreview?.pending() ?? 0) > 0) {
      // 同步路径不能等待预览落定：改走串行的异步收尾，由 stopNowAsync 先等预览 stream 关闭。
      this.schedulePublicOperation(async (): Promise<void> => {
        await this.stopNowAsync();
      });
      return;
    }
    this.streamCallDepth += 1;
    try {
      this.agcIngress.flush((frame: ProcessedAudioFrame): void => {
        this.feedAndDecode(frame);
      });
      if (this.isInputTerminated()) return;
      if (this.commitSpeakerTurnAtFinish()) return;
      // PCM has been streamed to the recognizer all along; just flush the tail to a final result.
      // Don't rebuild the stream afterwards (session is ending), so a soft reset is enough.
      let tailDecodeMs = 0;
      if (this.speakerVadEnabled) {
        tailDecodeMs = this.flushAdaptiveFinalTail(
          this.stream, 'speaker-terminal', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
      } else {
        tailDecodeMs = this.flushAdaptiveFinalTail();
      }
      this.stream.inputFinished();
      this.drain(true, false, true, tailDecodeMs);
      if (!this.callbackGate.isClosed()) this.notifyStopped();
    } catch (e) {
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `${e}`));
      });
    } finally {
      this.streamCallDepth -= 1;
      this.drainReentryQueue();
      this.releaseStreamIfClosed();
    }
  }

  private async stopNowAsync(): Promise<void> {
    if (this.isInputTerminated()) return;
    this.partialPreview?.stop();
    // 预览临时 stream 若仍在解码，先等它关闭：鼎桥层收到 isLast 即发 complete，complete 时
    // 不得残留本会话的原生 stream（压测 native stream ownership 门禁）。
    await this.partialPreview?.settle();
    if (this.isInputTerminated()) return;
    this.streamCallDepth += 1;
    try {
      await this.agcIngress.flushAsync(async (frame: ProcessedAudioFrame): Promise<void> => {
        await this.feedAndDecodeAsync(frame);
      });
      if (this.isInputTerminated()) return;
      if (await this.commitSpeakerTurnAtFinishAsync()) return;
      let tailDecodeMs = 0;
      if (this.speakerVadEnabled) {
        tailDecodeMs = await this.flushAdaptiveFinalTailAsync(
          this.stream, 'speaker-terminal', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
      } else {
        tailDecodeMs = await this.flushAdaptiveFinalTailAsync();
      }
      if (this.callbackGate.isClosed()) return;
      this.stream.inputFinished();
      await this.drainAsync(true, false, true, tailDecodeMs);
      if (!this.callbackGate.isClosed()) this.notifyStopped();
    } catch (e) {
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `${e}`));
      });
    } finally {
      this.streamCallDepth -= 1;
      await this.drainReentryQueueAsync();
      this.releaseStreamIfClosed();
    }
  }

  updateHotwords(words: string[], score: number = 1.5): void {
    this.config.hotwords = words.filter((word: string): boolean => word.trim().length > 0);
    this.config.hotwordsScore = score;
    Logger.w('updateHotwords requires recreating recognizer on Harmony first implementation');
  }

  private commitSpeakerTurnAtFinish(): boolean {
    const finalizer = this.svTurnFinalizer;
    if (!this.speakerVadEnabled || finalizer === undefined) return false;
    const config = this.effectiveSpeakerVad();
    const tail = config === undefined ? undefined : this.finishSliceTail(finalizer);
    if (config !== undefined && tail !== undefined) {
      const startedMs = Date.now();
      // 切片分只用于收尾离场判定，不覆盖流式最后一窗的分数（拒识回调上报用的是它）。
      const lastWindowScore = this.lastSpeakerVadScore;
      const score = this.scoreSamples(tail);
      this.lastSpeakerVadScore = lastWindowScore;
      this.observeFinishSliceScore(finalizer, config, score, startedMs);
    }
    const finishRecovery = finalizer.hasPendingFinishDeparture();
    const finishDiarization = finalizer.hasFinishDiarizationCandidate();
    if (!finalizer.hasPendingDeparture() && !finishRecovery && !finishDiarization) {
      this.discardPreparedSpeakerTurnPrefix();
      return false;
    }
    const committed = this.commitCleanSpeakerTurn(true, false, finishRecovery || finishDiarization, true);
    if (!committed) this.discardPreparedSpeakerTurnPrefix();
    return committed;
  }

  /**
   * 收尾切片检查（与安卓 maybeCommitFinishDeparture 同一规则）的输入：机主已确认、流式没判出离场时，
   * 取最后一段语音的 1.2 s。旁人只接 1~2 s 时流式窗口被机主尾音稀释，凑不出两跳低分，整句会按机主
   * 发布（0.3.36 真机：机主说完旁人紧接短句 60 段漏进 9 段）。不满足条件时返回 undefined，不判。
   */
  private finishSliceTail(finalizer: SpeakerTurnFinalizer): Float32Array | undefined {
    if (!finalizer.isTargetConfirmed() || finalizer.hasPendingDeparture()) return undefined;
    const sliceSamples = Math.round(ASR_SAMPLE_RATE_HZ * FINISH_DEPARTURE_SLICE_MS / 1000);
    if (finalizer.sampleCount() < sliceSamples) return undefined;
    const frameSamples = Math.max(1, Math.round(ASR_SAMPLE_RATE_HZ / 50));
    return speechAlignedTail(
      this.speakerPcmBuffers.speakerVadTail(sliceSamples * 3), sliceSamples, frameSamples);
  }

  /** 切片分低于收尾门限即记为离场，随后由收尾提交按收尾语义定位切点、定不出再退保守前缀。 */
  private observeFinishSliceScore(finalizer: SpeakerTurnFinalizer, config: SpeakerVadConfig,
    score: number | undefined, startedMs: number): void {
    if (score === undefined) return;
    const gate = speakerFinishSliceGateScore(config.threshold, finalizer.lowestTargetScore());
    const departed = finalizer.observeFinishSlice(score, gate);
    if (departed) this.syncSpeakerTurnState(finalizer);
    Logger.metric(`kind=SPEAKER_VAD sessionId=${this.sessionId} speaker_vad ` +
      `state=${departed ? 'finish_departure' : 'finish_target'} score=${score.toFixed(3)} ` +
      `threshold=${gate.toFixed(2)} inferMs=${Date.now() - startedMs}`);
  }

  /**
   * 收尾时把预解码前缀流上还在飞的任务等完。机主最后一个窗掉到 below 会异步起一条前缀预解码
   * （72000 样本约 1.2 s），紧接着 finish：若不等它落定就发 complete，调用方在 complete 时会数到
   * 这条流，而主流也因 svPrefixPreparationPending>0 暂不能释放（Mate 80 实测 M5 收尾 liveStreams=2，
   * 3/3 轮）。等完后由调用方决定用掉（切分）或丢弃（fail-open / 无离场）。
   */
  private async settlePreparedSpeakerTurnPrefixAsync(): Promise<void> {
    this.svPrefixExtensionFrozen = true;
    while (this.svPreparedPrefixTask !== undefined) await this.svPreparedPrefixTask;
    while (this.svInFlightPrefixTasks.length > 0) {
      await Promise.all(this.svInFlightPrefixTasks.slice());
    }
  }

  private async commitSpeakerTurnAtFinishAsync(): Promise<boolean> {
    if (!this.speakerVadEnabled) return false;
    if (!await this.drainSpeakerInferenceAsync()) return true;
    await this.settlePreparedSpeakerTurnPrefixAsync();
    if (this.callbackGate.isClosed()) return true;
    if (!this.speakerVadEnabled) return false;
    const finalizer = this.svTurnFinalizer;
    if (finalizer === undefined) return false;
    const config = this.effectiveSpeakerVad();
    const tail = config === undefined ? undefined : this.finishSliceTail(finalizer);
    if (config !== undefined && tail !== undefined) {
      const generation = this.speakerInferenceLane.generation();
      const startedMs = Date.now();
      const score = await this.scoreSamplesAsync(tail);
      if (this.callbackGate.isClosed()) return true;
      if (this.speakerInferenceLane.isCurrent(generation) && this.svTurnFinalizer === finalizer) {
        this.observeFinishSliceScore(finalizer, config, score, startedMs);
      }
    }
    const finishRecovery = finalizer.hasPendingFinishDeparture();
    const finishDiarization = finalizer.hasFinishDiarizationCandidate();
    if (!finalizer.hasPendingDeparture() && !finishRecovery && !finishDiarization) {
      this.discardPreparedSpeakerTurnPrefix();
      return false;
    }
    // 收尾不会再有音频：按收尾语义解析（不再等晚到强提示的右侧上下文），与安卓 containFinishDeparture 一致；
    // 否则只能退回保守前缀，把机主句尾 0.5~0.9 s 和旁人的话一起拒掉。
    const committed = await this.commitCleanSpeakerTurnAsync(
      true, false, finishRecovery || finishDiarization, true);
    // 没切分（fail-open / fail-closed / 配置已重置）就不会再用这条前缀流：收尾前关掉，别留到 close()。
    if (!committed && !this.callbackGate.isClosed()) this.discardPreparedSpeakerTurnPrefix();
    return committed;
  }

  setTargetSpeaker(embedding: Float32Array): void {
    if (embedding.length === 0) throw new Error('target speaker embedding must not be empty');
    if (this.targetExtractor !== undefined && embedding.length !== this.targetExtractor.dim) {
      throw new Error(`target speaker embedding dim=${embedding.length}, expected=${this.targetExtractor.dim}`);
    }
    this.targetSpeaker = embedding;
    this.targetSpeakerTemplates = [];
    this.targetSpeakerFinalTemplates = [];
  }

  /**
   * 注册样本的多模板（缺陷 #97）。同一人不同距离/信道的嵌入差异很大，注册时把它们合并成一个
   * 质心会稀释判别力：本机实测同一段"OKOK"，单独远场模板 0.372，三份合并只有 0.310，
   * 直接决定短指令是否被判成非机主。评分改为对每个模板取最大相似度。
   */
  setTargetSpeakerTemplates(templates: Float32Array[]): void {
    if (templates.length === 0) throw new Error('target speaker templates must not be empty');
    for (let i = 0; i < templates.length; i++) {
      if (templates[i].length === 0) throw new Error('target speaker template must not be empty');
      if (this.targetExtractor !== undefined && templates[i].length !== this.targetExtractor.dim) {
        throw new Error(`target speaker template dim=${templates[i].length}, expected=${this.targetExtractor.dim}`);
      }
    }
    this.targetSpeakerTemplates = templates;
  }

  /**
   * final 打分专用的多尺度模板（整文件 + 2 s 分段）。客户「OKOK」有效语音不到 1 s，对 8 s 整文件
   * 模板只有 0.37（刚过 0.35）；同尺度的分段模板把它抬到 0.44。只影响 final：流式确认与边界
   * 校验继续用 setTargetSpeakerTemplates 的整文件模板，非机主被"确认"的门槛不变。
   */
  setTargetSpeakerFinalTemplates(templates: Float32Array[]): void {
    for (let i = 0; i < templates.length; i++) {
      if (templates[i].length === 0) throw new Error('target speaker final template must not be empty');
      if (this.targetExtractor !== undefined && templates[i].length !== this.targetExtractor.dim) {
        throw new Error(`target speaker final template dim=${templates[i].length}, expected=${this.targetExtractor.dim}`);
      }
    }
    this.targetSpeakerFinalTemplates = templates;
  }

  /**
   * 与目标说话人的相似度：有多个注册模板时取最大，否则退回单模板。
   * forFinal=true 用 final 多尺度模板（为空时退回整文件模板）。
   */
  private targetSimilarity(embedding: Float32Array, single?: Float32Array,
    forFinal: boolean = false): number {
    const templates = forFinal && this.targetSpeakerFinalTemplates.length > 1 ?
      this.targetSpeakerFinalTemplates : this.targetSpeakerTemplates;
    if (templates.length > 1) {
      let best = -1;
      for (let i = 0; i < templates.length; i++) {
        const s = cosineSimilarity(embedding, templates[i]);
        if (s > best) best = s;
      }
      return best;
    }
    const target = single !== undefined ? single : this.targetSpeaker;
    return target === undefined ? -1 : cosineSimilarity(embedding, target);
  }
  setTargetSpeakerExtractor(extractor: SpeakerEmbeddingExtractor): void {
    if (this.targetSpeaker !== undefined && this.targetSpeaker.length !== extractor.dim) {
      throw new Error(`target speaker embedding dim=${this.targetSpeaker.length}, expected=${extractor.dim}`);
    }
    this.streamCallDepth += 1;
    try {
      this.targetExtractor = extractor;
      this.flushPendingSpeakerFinals();
    } finally {
      this.streamCallDepth -= 1;
      this.drainReentryQueue();
      this.releaseStreamIfClosed();
    }
  }
  setTargetSpeakerExtractorAsync(load: Promise<SpeakerEmbeddingExtractor>): void {
    this.targetExtractorLoad = load;
    load.then((extractor: SpeakerEmbeddingExtractor): void => {
      if (this.callbackGate.isClosed() || this.targetExtractorLoad !== load) return;
      this.setTargetSpeakerExtractor(extractor);
      this.targetExtractorLoad = undefined;
    }).catch((e: Object): void => {
      if (this.callbackGate.isClosed() || this.targetExtractorLoad !== load) return;
      this.targetExtractorLoad = undefined;
      const shouldReport = this.targetSpeakerEnabled || this.speakerVadEnabled ||
        this.pendingSpeakerFinals.length > 0;
      this.pendingSpeakerFinals = [];
      const stoppedWasPending = this.stopNotificationPending;
      this.stopNotificationPending = false;
      if (shouldReport) {
        this.callbackGate.invoke((): void => {
          this.callback.onError?.(new AsrError(
            AsrErrorCode.POSTPROCESS_FAILED, `speaker extractor load failed: ${e}`));
        });
      }
      // A failed deferred load must still complete stop(). The error callback may close the session,
      // in which case close() owns the stopped notification and this branch deliberately does nothing.
      if (stoppedWasPending && !this.callbackGate.isClosed()) this.notifyStopped();
    });
  }
  ensureTargetSpeakerExtractor(): void {
    const config = this.config.targetSpeaker;
    if (config === undefined || this.targetExtractor !== undefined) return;
    this.setTargetSpeakerExtractor(AmphionRuntime.getOrCreateSpeakerExtractor(
      this.context, config.modelPath, config.numThreads));
  }
  clearTargetSpeaker(): void { this.targetSpeaker = undefined; }
  setTargetSpeakerEnabled(enabled: boolean): void {
    this.targetSpeakerEnabled = enabled;
    const config = this.config.targetSpeaker;
    if (enabled && this.targetExtractor === undefined && this.targetExtractorLoad === undefined &&
      config !== undefined && config.deferLoad) {
      this.setTargetSpeakerExtractorAsync(AmphionRuntime.getOrCreateSpeakerExtractorAsync(
        this.context, config.modelPath, config.numThreads));
    }
  }
  setSpeakerVadEnabled(enabled: boolean): void {
    if (this.effectiveSpeakerVad() === undefined) {
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.('speaker VAD is not configured for this session');
      });
      return;
    }
    this.speakerVadEnabled = enabled;
    this.svAwaitingTargetAfterDeparture = false;
    if (enabled) {
      const config = this.config.targetSpeaker;
      if (this.targetExtractor === undefined && this.targetExtractorLoad === undefined &&
        config !== undefined && config.deferLoad) {
        // Do not block the caller's ArkTS thread while AudioCapturer is already delivering PCM.
        // Speaker VAD remains fail-open until this attaches, then scores the latest buffered window.
        this.setTargetSpeakerExtractorAsync(AmphionRuntime.getOrCreateSpeakerExtractorAsync(
          this.context, config.modelPath, config.numThreads));
      }
      this.ensureSpeakerTurnSegmenterLoad();
    }
    this.resetSpeakerVadState();
  }
  private ensureSpeakerTurnSegmenterLoad(): void {
    const target = this.config.targetSpeaker;
    if (target === undefined) {
      this.speakerVadEnabled = false;
      Logger.w('speaker VAD disabled because target speaker config is missing');
      return;
    }
    if (isSpeakerTurnSegmentationModelLoaded() || this.speakerTurnSegmenterLoad !== undefined ||
      this.speakerTurnSegmenterUnavailable) return;
    let load: Promise<void>;
    try {
      load = AmphionRuntime.getOrCreateSpeakerTurnSegmenterAsync(this.context, target.modelPath);
    } catch (e) {
      this.speakerTurnSegmenterUnavailable = true;
      Logger.w(`speaker diarizer unavailable; using acoustic resolver: ${e}`);
      return;
    }
    this.speakerTurnSegmenterLoad = load;
    load.then((): void => {
      if (this.callbackGate.isClosed() || this.speakerTurnSegmenterLoad !== load) return;
      this.speakerTurnSegmenterLoad = undefined;
    }).catch((e: Object): void => {
      if (this.callbackGate.isClosed() || this.speakerTurnSegmenterLoad !== load) return;
      this.speakerTurnSegmenterLoad = undefined;
      if (!this.speakerVadEnabled) return;
      this.speakerTurnSegmenterUnavailable = true;
      Logger.w(`speaker diarizer load failed; using acoustic resolver: ${e}`);
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(`speaker diarizer unavailable; using acoustic resolver: ${e}`);
      });
    });
  }
  isClosed(): boolean { return this.callbackGate.isClosed(); }
  close(): void {
    if (!this.callbackGate.close()) return;
    this.partialPreview?.stop();
    this.speakerInferenceLane.invalidate();
    this.svDeferredQuietEnd = undefined;
    this.svInferenceLoopActive = false;
    this.svQueuedInferences = [];
    this.speakerInferenceLane.whenIdle().then((): void => {
      this.releaseStreamIfClosed();
    }).catch((e: Object): void => {
      Logger.w(`session ${this.sessionId} speaker inference quiescence failed: ${e}`);
      this.releaseStreamIfClosed();
    });
    this.agcIngress.close();
    this.reentryQueue.clear();
    this.targetExtractorLoad = undefined;
    this.speakerTurnSegmenterLoad = undefined;
    this.pendingSpeakerFinals = [];
    this.discardPreparedSpeakerTurnPrefix();
    this.speakerPcmBuffers.clearAll();
    this.speakerWindowMemo.clear();
    this.effectiveSpeechBuffer.reset();
    // 归还 VAD 到空闲池,供后续会话复用(顺序场景保持 RSS 平)。closed 早退保证同一实例只归还一次,
    // 避免重复入池后被两个会话同时取出而重现共享污染。
    if (this.vad !== undefined) {
      AmphionRuntime.releaseVad(this.vadKey, this.vad);
      this.vad = undefined;
    }
    this.dispatchSessionMetrics();
    this.notifyStopped();
    this.releaseStreamIfClosed();
  }

  private shouldDeferSessionOperation(): boolean {
    return this.streamCallDepth > 0 || this.callbackGate.isInvoking();
  }

  private drainReentryQueue(): void {
    if (this.streamCallDepth > 0 || this.callbackGate.isInvoking()) return;
    this.reentryQueue.drain(
      (): boolean => this.callbackGate.isClosed(),
      (samples: Float32Array): void => { this.acceptPcmFloatNow(samples); },
      (): void => { this.stopNow(); });
  }

  private async drainReentryQueueAsync(): Promise<void> {
    if (this.streamCallDepth > 0 || this.callbackGate.isInvoking()) return;
    await this.reentryQueue.drainAsync(
      (): boolean => this.callbackGate.isClosed(),
      async (samples: Float32Array): Promise<void> => {
        await this.acceptPcmFloatNowAsync(samples);
      },
      async (): Promise<void> => { await this.stopNowAsync(); });
  }

  private drain(isFinal: boolean, restartAfterFinal: boolean = true, isLastFinal: boolean = false,
    initialDecodeDurationMs: number = 0): void {
    const decodeStartMs = Date.now();
    while (this.recognizer.isReady(this.stream)) {
      this.recognizer.decode(this.stream);
    }
    const decodeDurationMs = initialDecodeDurationMs + Date.now() - decodeStartMs;

    this.processDecodedResult(isFinal, restartAfterFinal, isLastFinal, decodeDurationMs);
  }

  private async drainAsync(isFinal: boolean, restartAfterFinal: boolean = true,
    isLastFinal: boolean = false, initialDecodeDurationMs: number = 0): Promise<void> {
    const decodeStartedAtMs = Date.now();
    const nativeDecodeDurationMs = await this.recognizer.decodeAsync(this.stream);
    if (nativeDecodeDurationMs > 0) {
      this.lastDecodeStartedAtMs = decodeStartedAtMs;
      this.lastDecodeFinishedAtMs = Date.now();
    }
    const decodeDurationMs = initialDecodeDurationMs + nativeDecodeDurationMs;
    if (this.callbackGate.isClosed()) return;
    await this.processDecodedResultAsync(
      isFinal, restartAfterFinal, isLastFinal, decodeDurationMs);
  }

  private async drainFinalWithSpeakerScoreAsync(isLastFinal: boolean,
    initialDecodeDurationMs: number = 0): Promise<void> {
    const scoreTask = this.prepareVadEndpointSpeakerScoreAsync();
    const decodeTask = this.recognizer.decodeAsync(this.stream);
    const settled = await Promise.all([scoreTask, decodeTask]);
    if (!settled[0] || this.callbackGate.isClosed()) return;
    await this.processDecodedResultAsync(
      true, false, isLastFinal, initialDecodeDurationMs + settled[1]);
  }

  private async processDecodedResultAsync(isFinal: boolean, restartAfterFinal: boolean,
    isLastFinal: boolean, decodeDurationMs: number): Promise<void> {
    const endpointReason = this.recognizer.getEndpointReason(this.stream);
    const nativeEndpoint = endpointReason !== OnlineEndpointReason.NONE;
    if (!isFinal && !isLastFinal && nativeEndpoint) {
      if (this.vadEndpointPending) return;
      if (this.speakerVadEnabled && this.svContextWaitStartedSample >= 0) {
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=hold-native-endpoint ` +
          `waitingSinceSample=${this.svContextWaitStartedSample}`);
        // The turn resolver explicitly needs later PCM. Do not wait for its inference lane here:
        // returning lets SessionAudioDispatcher advance the sample clock with that context.
        return;
      }
      const endpointResult = this.recognizer.getResult(this.stream);
      // Rule 1 only means the decoder has not emitted tokens after 2.4 s of trailing silence.
      // When VAD has already confirmed real speech inside this stream (e.g., ZM1-3-4 where the
      // opening phrase is still in the streaming lookahead buffer), do not suppress and hard-restart
      // away the audio; let decoding continue until real endpoint / final.
      if (!isFinal &&
        endpointReason === OnlineEndpointReason.RULE1 &&
        endpointResult.text.length === 0 &&
        endpointResult.tokens.length === 0 &&
        (this.vadSpeechActive || this.effectiveSpeechBuffer.hasVadSpeechEvidence())) {
        Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=native-rule1-deferred ` +
          `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
          `utterancePcmBytes=${this.pcmBytesAccepted} vadActive=${this.vadSpeechActive}`);
        return;
      }
      this.rememberSpeculativeTimestamps(endpointResult.timestamps);
      const endpointTransition = NativeEndpointTransitionPolicy.decide(
        endpointReason === OnlineEndpointReason.RULE3,
        endpointResult.text.length > 0 || endpointResult.tokens.length > 0);
      if (!this.announceNativeEndpoint(endpointReason, endpointTransition)) return;
      if (!await this.drainSpeakerInferenceAsync()) return;
      // A score from this same PCM slice may have opened a bounded turn-context wait. Keep the
      // already-announced endpoint pending and let later PCM resolve it without publishing a
      // speculative final or announcing the boundary twice.
      if (this.speakerVadEnabled && this.svContextWaitStartedSample >= 0 &&
        !this.pendingVadStopAtEndpoint) return;
      await this.finalizeAnnouncedVadEndpointAsync(decodeDurationMs);
      return;
    }
    if (isFinal) {
      if (!await this.drainSpeakerInferenceAsync()) return;
      if ((isLastFinal || this.hasCurrentStreamAsrEvidence()) &&
        !await this.prepareVadEndpointSpeakerScoreAsync()) return;
    }
    this.processDecodedResult(isFinal, restartAfterFinal, isLastFinal, decodeDurationMs);
  }

  private announceNativeEndpoint(endpointReason: OnlineEndpointReason,
    endpointTransition: NativeEndpointTransition): boolean {
    const endpointResult = this.recognizer.getResult(this.stream);
    this.rememberSpeculativeTimestamps(endpointResult.timestamps);
    Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=native ` +
      `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
      `utterancePcmBytes=${this.pcmBytesAccepted} textChars=${endpointResult.text.length} ` +
      `tokens=${endpointResult.tokens.length} nativeEndpointReason=${endpointReason} ` +
      `transition=${endpointTransition === NativeEndpointTransition.NATIVE_CHECKPOINT ?
        'native-checkpoint' : 'hard-restart'}`);
    this.endpointAtMs = Date.now();
    if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return false;
    this.pendingVadStopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
    this.pendingNativeEndpointTransition = endpointTransition;
    this.vadEndpointPending = true;
    return true;
  }

  private async drainSpeakerInferenceAsync(): Promise<boolean> {
    while (!this.callbackGate.isClosed()) {
      const generation = this.speakerInferenceLane.generation();
      await this.speakerInferenceLane.drain(generation);
      if (this.speakerInferenceLane.isCurrent(generation)) return true;
    }
    return false;
  }

  private processDecodedResult(isFinal: boolean, restartAfterFinal: boolean,
    isLastFinal: boolean, decodeDurationMs: number): void {

    const endpointReason = this.recognizer.getEndpointReason(this.stream);
    if (endpointReason !== OnlineEndpointReason.NONE) {
      if (!isFinal && this.vadEndpointPending) return;
      if (!isFinal && this.speakerVadEnabled && this.svContextWaitStartedSample >= 0) {
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=hold-native-endpoint ` +
          `waitingSinceSample=${this.svContextWaitStartedSample}`);
        return;
      }
      const endpointResult = this.recognizer.getResult(this.stream);
      // Rule 1 only means the decoder has not emitted tokens after 2.4 s of trailing silence.
      // When VAD has already confirmed real speech inside this stream (e.g., ZM1-3-4 where the
      // opening phrase is still in the streaming lookahead buffer), do not suppress and hard-restart
      // away the audio; let decoding continue until real endpoint / final.
      if (!isFinal &&
        endpointReason === OnlineEndpointReason.RULE1 &&
        endpointResult.text.length === 0 &&
        endpointResult.tokens.length === 0 &&
        (this.vadSpeechActive || this.effectiveSpeechBuffer.hasVadSpeechEvidence())) {
        Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=native-rule1-deferred ` +
          `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
          `utterancePcmBytes=${this.pcmBytesAccepted} vadActive=${this.vadSpeechActive}`);
        return;
      }
      this.rememberSpeculativeTimestamps(endpointResult.timestamps);
      const endpointTransition = NativeEndpointTransitionPolicy.decide(
        endpointReason === OnlineEndpointReason.RULE3 && !isFinal,
        endpointResult.text.length > 0 || endpointResult.tokens.length > 0);
      const preserveRule3Context = endpointTransition ===
        NativeEndpointTransition.NATIVE_CHECKPOINT;
      const endpointTransitionReason = preserveRule3Context ?
        'native-rule3-continuation' : 'native-endpoint';
      Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=native ` +
        `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
        `utterancePcmBytes=${this.pcmBytesAccepted} textChars=${endpointResult.text.length} ` +
        `tokens=${endpointResult.tokens.length} nativeEndpointReason=${endpointReason} ` +
        `transition=${preserveRule3Context ? 'native-checkpoint' : 'hard-restart'}`);
      this.endpointAtMs = Date.now();
      if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return;
      // A stop requested synchronously by this endpoint callback belongs to this exact result. It is
      // safe to promote here because the core is constructing the current final; the adapter still
      // never infers last-ness from its broader, asynchronous finishRequested flag.
      const stopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
      this.dispatchFinal(true, decodeDurationMs, isLastFinal || stopAtEndpoint);
      if (stopAtEndpoint) {
        if (!this.callbackGate.isClosed()) this.notifyStopped();
      } else if (!this.callbackGate.isClosed()) {
        if (preserveRule3Context) {
          this.commitRule3Segment(endpointTransitionReason);
        } else {
          this.finishUtterance(restartAfterFinal, endpointTransitionReason);
        }
      }
      return;
    }

    if (!isFinal) this.maybeCommitStablePrefix();
    const r = this.recognizer.getResult(this.stream);
    this.rememberSpeculativeTimestamps(r.timestamps);
    this.initialSilenceTracker.observeAsrResult(r.text, r.tokens.length);
    // Put a ceiling on how long a caller waits for a final. rule3 is supposed to
    // cut an utterance at 20 s, but GetEndpointReason reports the first matching
    // rule and on continuous speech it was measured never to reach rule3: 301 s
    // of speech with no pause over 200 ms produced finals up to 77.7 s apart,
    // and the stream's own length ran to 78 s against a buffer that holds 25 s.
    // Cut it here, where that length is known, so the wait is bounded whatever
    // the native endpointer decides.
    const utteranceCeilingSamples = longFormMaxUtteranceSamples(this.config.endpointRules);
    const streamSamples = this.publicSamplesFed - this.streamStartSample;
    const hitHardUtteranceCeiling =
      this.publicSamplesFed - this.streamStartSample >= utteranceCeilingSamples;
    const hitSoftPauseCut = !hitHardUtteranceCeiling &&
      shouldTriggerLongFormSoftPauseCut(
        streamSamples,
        utteranceCeilingSamples,
        this.vad !== undefined,
        this.vadEndpointPending,
        this.speakerVadEnabled && this.svContextWaitStartedSample >= 0,
        this.trailingSilenceMs,
      );
    if (!isFinal && r.text.length > 0 && (hitHardUtteranceCeiling || hitSoftPauseCut)) {
      Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=utterance-length ` +
        `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
        `utterancePcmBytes=${this.pcmBytesAccepted} textChars=${r.text.length} ` +
        `tokens=${r.tokens.length} maxUtteranceSec=${utteranceCeilingSamples / ASR_SAMPLE_RATE_HZ} ` +
        `softPause=${hitSoftPauseCut} trailingSilenceMs=${this.trailingSilenceMs}`);
      this.endpointAtMs = Date.now();
      if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return;
      // Flush the outgoing stream's encoder/decoder lookahead buffer before hard-restarting,
      // otherwise the last ~1.5 s of spoken audio (e.g., ZM3-1-8 "驾驶证和") is dropped.
      this.appendFinalTailSilence();
      this.stream.inputFinished();
      while (this.recognizer.isReady(this.stream)) {
        this.recognizer.decode(this.stream);
      }
      this.dispatchFinal(true, decodeDurationMs, isLastFinal);
      if (!this.callbackGate.isClosed()) {
        this.finishUtterance(restartAfterFinal, 'utterance-length');
      }
      return;
    }
    // 正式 stream 已出字：本会话的首字已有，预览到此为止，之后只发正式 partial。
    if (!isFinal && r.text.length > 0) this.partialPreview?.finishForSession();
    if (isFinal) {
      this.dispatchFinal(false, decodeDurationMs, isLastFinal);
      if (!this.callbackGate.isClosed()) this.finishUtterance(restartAfterFinal);
    } else if (r.text !== this.lastPartialText) {
      this.lastPartialText = r.text;
      // Speaker VAD only corrects committed finals. Partials remain speculative so adapters can
      // preserve the caller's requested real-time callback behavior.
      const result = new AsrResult();
      result.text = r.text;
      result.tokens = r.tokens;
      result.timestamps = r.timestamps;
      if (this.firstPartialLatencyMs < 0 && this.firstPcmMs >= 0) {
        this.firstPartialLatencyMs = Date.now() - this.firstPcmMs;
      }
      if (!this.callbackGate.invoke((): void => { this.callback.onPartial?.(result.text); })) return;
      this.callbackGate.invoke((): void => { this.callback.onPartialResult?.(result); });
    }
  }

  private dispatchFinal(endpointTriggered: boolean, decodeDurationMs: number,
    isLast: boolean = false, audioEndSample: number = this.publicSamplesFed,
    forceReject: boolean = false): boolean {
    this.partialPreview?.stop();
    const native = this.recognizer.getResult(this.stream);
    if (native.text.length > 0) this.partialPreview?.finishForSession();
    this.rememberSpeculativeTimestamps(native.timestamps);
    // Once vadBegin has conclusively expired without speech, inputFinished() may still expose a
    // speculative decoder token from the bounded non-speech prefix. It cannot retroactively turn
    // the already-decided initial-silence session into speech.
    const discardInitialSilenceResult = this.initialSilenceTracker.shouldDiscardAsrResult();
    const hasEvidence = !discardInitialSilenceResult &&
      (native.text.length > 0 || native.tokens.length > 0);
    this.initialSilenceTracker.observeAsrResult(native.text, native.tokens.length);
    const result = new AsrResult();
    result.rawText = discardInitialSilenceResult ? '' : native.text;
    result.text = discardInitialSilenceResult ? '' : native.text;
    result.tokens = discardInitialSilenceResult ? [] : native.tokens;
    result.timestamps = discardInitialSilenceResult ? [] :
      this.toSessionGlobalTimestamps(native.timestamps);
    result.isLast = isLast;
    ResultAudioTimeline.record(result, audioEndSample);
    const cleanPrefixSpeakerScore = this.svCleanPrefixSpeakerScore;
    const speakerScorePrepared = this.svSpeakerScorePrepared;
    this.svCleanPrefixSpeakerScore = undefined;
    this.svSpeakerScorePrepared = false;
    if (cleanPrefixSpeakerScore !== undefined) {
      result.speakerScore = cleanPrefixSpeakerScore;
      result.isTargetSpeaker = cleanPrefixSpeakerScore >=
        (this.config.targetSpeaker?.threshold ?? Number.POSITIVE_INFINITY);
    }
    const postStartMs = Date.now();
    if (this.itn !== undefined && result.text.length > 0) {
      try {
        const normalized = this.itn.normalizeWithAlignment(result.text);
        result.textNormalization = {
          text: normalized.text,
          spans: normalized.spans.map((span: WetextItnSpan): AsrTextNormalizationSpan => ({
            sourceBegin: span.sourceBegin, sourceEnd: span.sourceEnd,
            textBegin: span.textBegin, textEnd: span.textEnd,
          })),
        };
        result.text = result.textNormalization.text;
      } catch (e) {
        if (!this.callbackGate.invoke((): void => {
          this.callback.onError?.(new AsrError(AsrErrorCode.POSTPROCESS_FAILED, `ITN failed: ${e}`));
        })) return false;
      }
    }
    if (this.punctuation !== undefined && result.text.length > 0) {
      try {
        const beforePunct: string = result.text;
        result.text = dropPunctuationSpacing(
          beforePunct, this.punctuation.addPunct(beforePunct));
      } catch (e) {
        if (!this.callbackGate.invoke((): void => {
          this.callback.onError?.(new AsrError(AsrErrorCode.POSTPROCESS_FAILED, `${e}`));
        })) return false;
      }
    }
    const postProcessMs = Date.now() - postStartMs;
    const boundary = this.effectiveSpeechBuffer.resolveFinal(result.text, hasEvidence, isLast);
    // Speaker VAD's raw tail belongs to the native stream. The effective scoring buffer deliberately
    // spans a suppressed token-only endpoint, but the next stream must not score this segment again.
    if (!boundary.publish) {
      Logger.metric(`kind=RESULT_SUPPRESSED sessionId=${this.sessionId} ` +
        `reason=${boundary.reason.length > 0 ? boundary.reason : 'effective-speech-boundary'} ` +
        `streamGeneration=${this.streamGeneration} ` +
        `totalPcmBytes=${this.totalPcmBytes} utterancePcmBytes=${this.pcmBytesAccepted} ` +
        `hasEvidence=${hasEvidence} textChars=${native.text.length} tokens=${native.tokens.length}`);
      if (this.speakerVadEnabled) this.speakerPcmBuffers.clearNativeSegment();
      // 纯静音空端点（无 ASR 证据且本句未检出任何 VAD 语音）：清掉静音累积，防止
      // fallbackSamples 随静音时长无限滚雪球（缺陷 #98）。token-only 端点（hasEvidence=true）
      // 或已有 VAD 语音时保留回退缓冲，满足声纹跨 native 边界契约。
      if (!hasEvidence && !this.vadSpeechActive &&
        !this.effectiveSpeechBuffer.hasVadSpeechEvidence()) {
        this.speakerPcmBuffers.clearAll();
      }
      if (!isLast) return hasEvidence;
      // 末条被门禁拦下时仍以空文本收尾，保证每个正常会话恰好一次 isLast；
      // 否则鼎桥层收不到末条，只能等 STOP_FALLBACK_DELAY_MS 兜底补发。
      result.rawText = '';
      result.text = '';
      result.tokens = [];
      result.timestamps = [];
      result.tokenConfidences = [];
      result.textNormalization = undefined;
      result.speakerScore = undefined;
      result.isTargetSpeaker = undefined;
    }
    // 被拦下的末条已清空文本，不再拿这句的音频打声纹分。
    const scoreEvidence = boundary.publish && hasEvidence;
    const targetConfig = this.config.targetSpeaker;
    const minSpeakerSamples = targetConfig === undefined ? Number.MAX_SAFE_INTEGER :
      Math.round(targetConfig.minSegSec * ASR_SAMPLE_RATE_HZ);
    const utteranceSamples = this.targetSpeakerEnabled ?
      this.finalSpeakerScoreSamples() : new Float32Array(0);
    const scoreSelection =
      selectSpeakerScoreSamples(boundary.samples, utteranceSamples, minSpeakerSamples, scoreEvidence);
    if (this.targetSpeakerEnabled) {
      Logger.d(`session ${this.sessionId} ` + speakerScoreSelectionDiagnostic(
        scoreSelection, boundary.samples.length, utteranceSamples.length,
        minSpeakerSamples, ASR_SAMPLE_RATE_HZ, scoreEvidence));
    }
    if (scoreSelection.source === 'utterance') {
      if (!this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(
          `speaker score fallback: effectiveSpeech=${Math.round(
            boundary.samples.length * 1000 / ASR_SAMPLE_RATE_HZ)}ms, ` +
          `utterancePcm=${Math.round(utteranceSamples.length * 1000 / ASR_SAMPLE_RATE_HZ)}ms`);
      })) return false;
    }
    this.utteranceIndex += 1;
    const pending = new PendingSpeakerFinal(
      result,
      scoreSelection.samples,
      endpointTriggered ? this.endpointAtMs : -1,
      decodeDurationMs,
      postProcessMs,
      this.utteranceIndex,
      Math.round(this.pcmBytesAccepted * 1000 / 32000),
      this.firstPartialLatencyMs,
      this.firstPcmMs < 0 ? this.utteranceStartMs : this.firstPcmMs,
      this.pcmBytesAccepted,
      speakerScorePrepared,
      this.speakerVadEnabled,
      this.effectiveSpeakerVad()?.threshold ?? Number.POSITIVE_INFINITY,
      this.svRejectCurrentUtterance,
      this.svTargetConfirmed,
      this.svBestTargetScore,
      this.lastSpeakerVadScore,
      scoreEvidence,
      forceReject);
    this.utteranceStartMs = Date.now();
    this.pcmBytesAccepted = 0;
    this.firstPcmMs = -1;
    this.firstPartialLatencyMs = -1;
    if (endpointTriggered) this.endpointAtMs = -1;
    this.speakerPcmBuffers.clearAll();

    if (result.isTargetSpeaker !== false &&
      (scoreSelection.samples.length > 0 || this.pendingSpeakerFinals.length > 0) &&
      (this.targetSpeakerEnabled || this.speakerVadEnabled) &&
      this.targetExtractor === undefined &&
      this.targetExtractorLoad !== undefined) {
      this.pendingSpeakerFinals.push(pending);
      return hasEvidence;
    }
    this.deliverSpeakerFinal(pending);
    return hasEvidence;
  }

  /** 这一句的流式"已确认"能不能把 final 门限降回调用方阈值，见 speakerStreamingConfirmCounts。 */
  private speakerVadGateConfirmed(pending: PendingSpeakerFinal): boolean {
    if (this.svAwaitingTargetAfterDeparture) return false;
    return speakerStreamingConfirmCounts(pending.speakerVadTargetConfirmed,
      this.svTargetPublishedInSession, pending.speakerVadBestTargetScore);
  }

  private deliverSpeakerFinal(pending: PendingSpeakerFinal): void {
    if (!pending.speakerScorePrepared && pending.result.isTargetSpeaker !== false &&
      pending.result.speakerScore === undefined) {
      this.applyTargetSpeaker(pending.result, pending.samples);
    }
    // Score-only verification intentionally uses TargetSpeakerConfig.threshold (Dingqiao sets -1
    // so every real score is reported). Speaker VAD owns a separate business gate and must always
    // reinterpret the same numeric score with its own threshold, raised to the measured floor
    // when its streaming machine never confirmed this utterance.
    if (pending.speakerVadEnabled && pending.result.speakerScore !== undefined) {
      // 离场后重放的句子还没重新确认目标，即使流式状态仍是"已确认"也要用收紧后的门限。
      pending.result.isTargetSpeaker = pending.result.speakerScore >=
        speakerFinalGateScore(pending.speakerVadThreshold,
          this.speakerVadGateConfirmed(pending));
    }
    // 到达前缀自身分数若已达到未确认安全门限（0.45+），不再盲拒（修复室内真机高分前缀被误截）。
    const arrivalFloor = speakerFinalGateScore(pending.speakerVadThreshold, false);
    const arrivalForceReject = pending.forceRejectArrivalPrefix &&
      (pending.result.speakerScore === undefined || pending.result.speakerScore < arrivalFloor);
    const effectiveRejectCurrent = pending.speakerVadRejectCurrent || arrivalForceReject;
    const speakerVadReject = shouldRejectSpeakerVadFinal(
      pending.speakerVadEnabled, effectiveRejectCurrent,
      pending.speakerVadTargetConfirmed, pending.result.isTargetSpeaker);
    if (pending.speakerVadEnabled) {
      // 分数与门限一起落日志：精度评测要看机主最低分和非机主最高分离门限各有多远，
      // 只有 reject 结果看不出余量。
      const gateScore = speakerFinalGateScore(pending.speakerVadThreshold,
        this.speakerVadGateConfirmed(pending));
      const gateRejected = speakerVadReject || pending.result.isTargetSpeaker === false;
      Logger.metric(`kind=SPEAKER_FINAL_GATE sessionId=${this.sessionId} ` +
        `isLast=${pending.result.isLast} reject=${gateRejected} ` +
        `targetConfirmed=${pending.speakerVadTargetConfirmed} ` +
        `bestWindow=${pending.speakerVadBestTargetScore === undefined ? 'none' :
          pending.speakerVadBestTargetScore.toFixed(3)} ` +
        `rejectCurrent=${effectiveRejectCurrent} hasEvidence=${pending.hasEvidence} ` +
        `score=${pending.result.speakerScore === undefined ? 'none' :
          pending.result.speakerScore.toFixed(3)} gateScore=${gateScore.toFixed(3)} ` +
        `pcmMs=${Math.round(pending.samples.length * 1000 / ASR_SAMPLE_RATE_HZ)} ` +
        `utteranceIndex=${pending.utteranceIndex}`);
    }
    if (speakerVadReject) {
      if (pending.hasEvidence && pending.result.speakerScore === undefined &&
        pending.speakerVadLastScore !== undefined) {
        pending.result.speakerScore = pending.speakerVadLastScore;
      }
      pending.result.isTargetSpeaker = false;
      // A rejected Speaker VAD final is a lifecycle signal, not a transcription result. Redact
      // every textual/token field so direct Runtime clients cannot recover a known-uncertain tail.
      pending.result.rawText = '';
      pending.result.textNormalization = undefined;
      pending.result.text = '';
      pending.result.tokens = [];
      pending.result.timestamps = [];
      pending.result.tokenConfidences = [];
    }
    if (this.callbackGate.isClosed()) return;
    if (pending.result.isTargetSpeaker === false) {
      this.svPrecededByRejectedUtterance = true;
      if (!this.callbackGate.invoke((): void => {
        this.callback.onFinalRejected?.(pending.result);
      })) return;
    } else {
      // 真正发布了一条机主 final，才认为换人后的重放段重新确认了目标。
      this.svAwaitingTargetAfterDeparture = false;
      this.svTargetPublishedInSession = true;
      this.svPrecededByRejectedUtterance = false;
      if (!this.callbackGate.invoke((): void => {
        this.callback.onFinal?.(pending.result.text, pending.result.confidence);
      })) return;
      if (!this.callbackGate.invoke((): void => {
        this.callback.onFinalResult?.(pending.result);
      })) return;
    }

    const metrics = new AmphionMetrics();
    metrics.kind = AmphionMetricsKind.UTTERANCE;
    metrics.language = this.language;
    metrics.sessionId = this.sessionId;
    metrics.utteranceIndex = pending.utteranceIndex;
    metrics.utteranceDurationMs = pending.utteranceDurationMs;
    metrics.decodeDurationMs = pending.decodeDurationMs;
    metrics.postProcessMs = pending.postProcessMs;
    metrics.firstPartialLatencyMs = pending.firstPartialLatencyMs;
    metrics.endpointToFinalLatencyMs = pending.endpointAtMs >= 0 ? Date.now() - pending.endpointAtMs : -1;
    metrics.utteranceE2eLatencyMs = Date.now() - pending.utteranceStartedMs;
    metrics.rtf = metrics.utteranceDurationMs > 0 ? pending.decodeDurationMs / metrics.utteranceDurationMs : -1;
    metrics.pcmBytesAccepted = pending.pcmBytesAccepted;
    if (pending.utteranceIndex === 1) {
      metrics.engineReadyMs = this.engineReadyMs;
      metrics.assetInstallMs = 0;
      metrics.assetTotalBytes = 0;
      metrics.nativeRssMbAtReady = -1;
    }
    if (metrics.rtf >= 0) this.rtfValues.push(metrics.rtf);
    this.callbackGate.invoke((): void => { this.callback.onMetrics?.(metrics); });
    Logger.metric(metrics.toLogLine());
  }

  private flushPendingSpeakerFinals(): void {
    if (this.targetExtractor === undefined || this.pendingSpeakerFinals.length === 0) return;
    const pending = this.pendingSpeakerFinals;
    this.pendingSpeakerFinals = [];
    for (let i = 0; i < pending.length; i++) {
      if (this.callbackGate.isClosed()) break;
      this.deliverSpeakerFinal(pending[i]);
    }
    if (this.stopNotificationPending && !this.callbackGate.isClosed()) {
      this.stopNotificationPending = false;
      this.notifyStopped();
    }
  }

  private createVad(): SherpaVad {
    if (this.layout.vadModel === undefined) throw new Error('VAD model is not packaged');
    if (this.config.vadConfig.modelType === VadModelType.TEN_VAD) {
      throw new Error('TEN_VAD is declared but ten-vad model is not packaged in Harmony HAR');
    }
    this.vadWindowSize = 512;
    const vc = this.config.vadConfig;
    // Check out a VAD from the free list (or a fresh isolated instance if a concurrent session holds
    // the pooled one). reset() drops any state left by a previous owner; released back to the pool in close().
    this.vadKey = AmphionRuntime.vadKeyFor(
      this.layout.vadModel, vc.threshold, vc.minSpeechDurationSec, vc.minSilenceDurationSec, vc.maxSpeechDurationSec);
    const vad = AmphionRuntime.acquireVad(
      this.context, this.layout.vadModel, vc.threshold, vc.minSpeechDurationSec, vc.minSilenceDurationSec, vc.maxSpeechDurationSec);
    vad.reset();
    return vad;
  }

  // Android-aligned chunk pipeline: feed every chunk to the recognizer in full (so partials stay
  // real-time) and let the VAD only gate / drive a more sensitive active endpoint. sherpa's own
  // endpoint rules stay enabled as a backstop in case the VAD active endpoint misses.
  private feedAndDecode(frame: ProcessedAudioFrame): void {
    let offset = 0;
    while (offset < frame.raw.length && !this.isInputTerminated() &&
      !this.initialSilenceTracker.hasTimedOut()) {
      const remaining = frame.raw.length - offset;
      let chunkSize = this.initialSilenceTracker.isArmed() ?
        Math.min(remaining, INITIAL_DECISION_CHUNK_SAMPLES) : remaining;
      if (this.speakerVadEnabled) {
        const speakerVad = this.effectiveSpeakerVad();
        if (speakerVad !== undefined) {
          chunkSize = Math.min(chunkSize, this.speakerVadScoreScheduler(speakerVad).samplesUntilNextScore());
        }
      }
      this.feedChunkAndDecode(
        frame.raw.slice(offset, offset + chunkSize),
        frame.processed.slice(offset, offset + chunkSize));
      offset += chunkSize;
    }
  }

  private async feedAndDecodeAsync(frame: ProcessedAudioFrame): Promise<void> {
    let offset = 0;
    while (offset < frame.raw.length && !this.isInputTerminated() &&
      !this.initialSilenceTracker.hasTimedOut()) {
      const remaining = frame.raw.length - offset;
      let chunkSize = this.initialSilenceTracker.isArmed() ?
        Math.min(remaining, INITIAL_DECISION_CHUNK_SAMPLES) : remaining;
      if (this.speakerVadEnabled) {
        const speakerVad = this.effectiveSpeakerVad();
        if (speakerVad !== undefined) {
          chunkSize = Math.min(chunkSize, this.speakerVadScoreScheduler(speakerVad).samplesUntilNextScore());
        }
      }
      await this.feedChunkAndDecodeAsync(
        frame.raw.slice(offset, offset + chunkSize),
        frame.processed.slice(offset, offset + chunkSize));
      offset += chunkSize;
    }
  }

  private feedChunkAndDecode(rawSamples: Float32Array, processedSamples: Float32Array,
    replay: boolean = false): void {
    if (this.callbackGate.isClosed() ||
      (!replay && this.initialSilenceTracker.hasTimedOut())) return;
    if (!replay) this.publicSamplesFed += rawSamples.length;
    if (!replay) this.partialPreview?.observe(processedSamples);
    if (!replay) this.initialSilenceTracker.observeAcousticSamples(rawSamples);
    // 发布门禁（resolveFinal）要靠这里的窗证据判断"非空文本有没有独立于识别器的语音支撑"，
    // 与是否开机主识别无关：只在声纹开启时喂音频，会让普通转写场景的门禁因 processedWindows=0
    // 而整体放行（客户 #92 的"嗯"就是这样漏出来的）。保留的 PCM 有 UTT_MAX_SAMPLES 上限。
    this.effectiveSpeechBuffer.observe(rawSamples);
    // Speaker VAD resets at native stream boundaries; fallback scoring resets only at a public final.
    // The two buffers must remain independent when a token-only native endpoint is suppressed.
    this.speakerPcmBuffers.observe(
      rawSamples, this.speakerVadEnabled, this.targetSpeakerEnabled || this.speakerVadEnabled);
    if (this.speakerVadEnabled) {
      const speakerVad = this.effectiveSpeakerVad();
      if (speakerVad !== undefined) {
        this.speakerTurnFinalizer(speakerVad).accept(rawSamples, processedSamples);
        // Score before feeding this deadline slice to the speculative ASR stream. If a departure is
        // confirmed, clean replay owns the slice and a simultaneous native endpoint cannot publish
        // the already contaminated speculative result first.
        if (this.maybeTriggerSpeakerVadEndpoint(rawSamples.length)) return;
      }
    }

    const resetGenerationBefore = this.recognizerResetGeneration;
    this.feedRecognizer(processedSamples, false);
    if (this.callbackGate.isClosed()) return;
    if (this.vad === undefined) return;
    if (this.recognizerResetGeneration !== resetGenerationBefore) {
      // sherpa endpoint already cut + reset the stream; resync VAD/speaker state to segment start.
      this.resetVadGateState();
      return;
    }

    // Keep Silero on caller PCM so AGC cannot move VAD/endpoint boundaries. Silero requires
    // window-aligned feeds (512); slice into windows and retain the remainder.
    const merged = this.vadCarry.length === 0 ? rawSamples :
      concatFloat32([this.vadCarry, rawSamples]);
    let i = 0;
    let anySpeech = false;
    let anySilence = false;
    while (i + this.vadWindowSize <= merged.length) {
      this.vad.acceptWaveform(merged.slice(i, i + this.vadWindowSize));
      this.vadProcessedSamples += this.vadWindowSize;
      while (!this.vad.isEmpty()) {
        // 只需要段的位置与长度，不碰样本。front() 必须构造 Float32Array，而 ArkTS 即使
        // 在尺寸正确的 ArrayBuffer 上也拒绝 napi_create_typedarray（实测 n=42496 /
        // 169984 字节），抛出 "Error: Invalid parameter" 并把整条会话带走。
        const segment = this.vad.frontMeta();
        this.vadLastSpeechEndSample = segment.start + segment.n;
        this.vad.pop();
      }
      if (this.vad.isDetected()) anySpeech = true; else anySilence = true;
      i += this.vadWindowSize;
    }
    this.vadCarry = i < merged.length ? merged.slice(i, merged.length) : new Float32Array(0);

    const initialSilenceTimedOut = replay ? false :
      this.initialSilenceTracker.observeVad(i, anySpeech);
    if (anySpeech) {
      this.effectiveSpeechBuffer.confirmSpeech();
      const notifySpeechBegin = !this.vadSpeechActive;
      // Publish state before the callback. Reentrant writes are queued, but cancel/shutdown may still
      // close this session synchronously and must observe a coherent transition.
      this.vadSpeechActive = true;
      this.trailingSilenceMs = 0;
      this.vadEndpointRecheckSample = 0;
      if (!replay && notifySpeechBegin && this.lastPartialText.length === 0) this.partialPreview?.start();
      if (!replay && notifySpeechBegin && !this.callbackGate.invoke((): void => {
        this.callback.onSpeechBegin?.();
      })) return;
    } else if (!replay && initialSilenceTimedOut) {
      if (this.initialSilenceTracker.confirmSpeechLikeActivity()) return;
      if (this.initialSilenceTracker.needsAsrProbe() && this.probeInitialSpeechAtTimeout()) return;
      if (this.initialSilenceTracker.confirmTimeout()) {
        this.callbackGate.invoke((): void => { this.callback.onInitialSilenceTimeout?.(); });
      }
      return;
    } else if (anySilence && this.vadSpeechActive) {
      // A completed 512-sample VAD window includes carry from earlier caller frames.
      // Count those classified samples, not just the frame that completed the window.
      // Native segment.end excludes its silence-confirmation window. Include it in vadEnd.
      this.trailingSilenceMs = this.vadLastSpeechEndSample >= 0 ?
        (this.vadProcessedSamples - this.vadLastSpeechEndSample) * 1000 / ASR_SAMPLE_RATE_HZ :
        this.trailingSilenceMs + i * 1000 / ASR_SAMPLE_RATE_HZ;
      const activeEpMs = this.sessionConfig.endpointSilenceMs ?? this.config.vadConfig.activeEndpointSilenceMs;
      if (activeEpMs > 0 && this.trailingSilenceMs >= activeEpMs &&
        this.publicSamplesFed >= this.vadEndpointRecheckSample) {
        const waitSeconds = this.recognizer.getVadEndpointWaitSeconds(this.stream, activeEpMs / 1000);
        if (waitSeconds > 0) {
          this.vadEndpointRecheckSample = this.publicSamplesFed + Math.ceil(waitSeconds * ASR_SAMPLE_RATE_HZ);
        } else {
          this.vadSpeechActive = false;
          this.trailingSilenceMs = 0;
          this.triggerVadActiveEndpoint();
          return;
        }
      }
    }
  }

  private async feedChunkAndDecodeAsync(rawSamples: Float32Array,
    processedSamples: Float32Array, replay: boolean = false): Promise<void> {
    if (this.callbackGate.isClosed() ||
      (!replay && this.initialSilenceTracker.hasTimedOut())) return;
    let replayedBoundary = false;
    if (!replay && this.svEndpointReady) {
      // The async scorer can settle between public audio submissions. Close that boundary before
      // observing this slice, then feed the slice into the freshly reset/replayed stream.
      await this.finalizeReadySpeakerEndpointAsync();
      if (this.callbackGate.isClosed() || this.svEndpointReady) return;
      replayedBoundary = true;
    }
    const speakerVadConsecutiveBelow = this.effectiveSpeakerVad()?.consecutiveBelow ?? 1;
    if (!replayedBoundary && !replay && shouldSettleSpeakerInferenceBeforeNextSlice(
      this.svInferenceLoopActive, this.svTargetConfirmed, this.svBelowCount,
      speakerVadConsecutiveBelow, this.svAwaitingTargetAfterDeparture)) {
      // Settle the score for already-owned PCM before assigning this slice to an utterance. A low
      // score may close and reject the previous speaker turn; observing this slice first would then
      // discard the beginning of a returning target when that rejected turn resets its buffers.
      if (!await this.drainSpeakerInferenceAsync() || this.callbackGate.isClosed()) return;
      if (this.svEndpointReady) {
        await this.finalizeReadySpeakerEndpointAsync();
        if (this.callbackGate.isClosed() || this.svEndpointReady) return;
        replayedBoundary = true;
      }
    }
    let deferredVadAdvance: VadGateAdvance | undefined;
    if (!replayedBoundary && !replay && this.svSilentDeparturePending) {
      deferredVadAdvance = await this.advanceVadGateAsync(rawSamples, replay);
      if (this.callbackGate.isClosed()) return;
      if (!deferredVadAdvance.vadEndpoint && this.vad?.isDetected()) {
        // Keep returning PCM outside the old turn until its boundary settles. A clean split
        // replays its old suffix, while an unresolved fallback clears it; neither owns this slice.
        await this.triggerSpeakerVadEndpointAsync();
        replayedBoundary = true;
        deferredVadAdvance = undefined;
      }
    }
    if (replayedBoundary) {
      // 干净切分重放后缀后，scheduler 到下个打分点的剩余样本数（由非帧对齐切点决定，如 295）
      // 可能小于外层已切好的 rawSamples（如 320），必须在递归前重新按 deadline 切片。
      let offset = 0;
      while (offset < rawSamples.length && !this.callbackGate.isClosed() &&
        (replay || !this.initialSilenceTracker.hasTimedOut())) {
        let chunkSize = rawSamples.length - offset;
        const scheduler = this.speakerVadEnabled ? this.svScoreScheduler : undefined;
        if (scheduler !== undefined) {
          chunkSize = Math.min(chunkSize, scheduler.samplesUntilNextScore());
        }
        await this.feedChunkAndDecodeAsync(
          rawSamples.slice(offset, offset + chunkSize),
          processedSamples.slice(offset, offset + chunkSize),
          replay);
        offset += chunkSize;
      }
      return;
    }
    if (!replay) this.publicSamplesFed += rawSamples.length;
    if (!replay) this.partialPreview?.observe(processedSamples);
    if (!replay) this.initialSilenceTracker.observeAcousticSamples(rawSamples);
    // 发布门禁（resolveFinal）要靠这里的窗证据判断"非空文本有没有独立于识别器的语音支撑"，
    // 与是否开机主识别无关：只在声纹开启时喂音频，会让普通转写场景的门禁因 processedWindows=0
    // 而整体放行（客户 #92 的"嗯"就是这样漏出来的）。保留的 PCM 有 UTT_MAX_SAMPLES 上限。
    this.effectiveSpeechBuffer.observe(rawSamples);
    this.speakerPcmBuffers.observe(
      rawSamples, this.speakerVadEnabled, this.targetSpeakerEnabled || this.speakerVadEnabled);
    if (this.speakerVadEnabled) {
      const speakerVad = this.effectiveSpeakerVad();
      if (speakerVad !== undefined) {
        this.speakerTurnFinalizer(speakerVad).accept(rawSamples, processedSamples);
      }
    }

    // Advance the PCM clock before any speaker ONNX or ASR decode. Keep the normal confirmed-target
    // path parallel, but settle an unresolved speaker boundary before this slice enters the
    // speculative ASR stream. This prevents a rejected speaker from consuming the first words of a
    // returning target without serializing every high-confidence target hop.
    const speakerInferenceNeedsAsrEvidence = !replay && this.initialSilenceTracker.isArmed();
    const speakerBoundaryUnresolved = !this.svTargetConfirmed || this.svBelowCount > 0 ||
      this.svAwaitingTargetAfterDeparture;
    const vadAdvance = deferredVadAdvance ?? await this.advanceVadGateAsync(rawSamples, replay);
    if (this.callbackGate.isClosed()) return;
    if (!speakerInferenceNeedsAsrEvidence) {
      this.enqueueSpeakerVadInference(rawSamples.length);
      const speakerInferenceBackpressured = this.svQueuedInferences.length > 0;
      if ((speakerBoundaryUnresolved || speakerInferenceBackpressured) &&
        !await this.drainSpeakerInferenceAsync()) return;
    }
    if (!vadAdvance.vadEndpoint && this.svEndpointReady) {
      await this.finalizeReadySpeakerEndpointAsync();
      return;
    }

    const resetGenerationBefore = this.recognizerResetGeneration;
    await this.feedRecognizerAsync(processedSamples, false);
    if (this.callbackGate.isClosed()) return;
    if (speakerInferenceNeedsAsrEvidence) {
      // vadBegin 未解除的片等解码后才入队；仍未解除的静音跳在 enqueue 里按 quiet pre-target 延后、不跑 ONNX。
      // 但时钟必须走过每一片：finalizer 与 speakerPcmBuffers 已收下这段 PCM，少走一片，之后每个窗的 endSample
      // 都比真实位置早，离场时安全前缀被缩短同样长度（客户 P6：vadBegin=5000 时只剩 0.5 s，机主句被整句拒掉）。
      this.enqueueSpeakerVadInference(rawSamples.length);
    }
    if (this.recognizerResetGeneration !== resetGenerationBefore) {
      this.resetVadGateState();
      return;
    }
    if (vadAdvance.initialSilenceTimedOut) {
      if (this.initialSilenceTracker.confirmSpeechLikeActivity()) return;
      if (this.initialSilenceTracker.needsAsrProbe() &&
        await this.probeInitialSpeechAtTimeoutAsync()) return;
      if (this.initialSilenceTracker.confirmTimeout()) {
        this.callbackGate.invoke((): void => { this.callback.onInitialSilenceTimeout?.(); });
      }
      return;
    }
    if (vadAdvance.vadEndpoint) {
      if (this.svSilentDeparturePending && !this.svRejectCurrentUtterance && !this.vadEndpointPending) {
        const activeEpMs = this.sessionConfig.endpointSilenceMs ??
          this.config.vadConfig.activeEndpointSilenceMs;
        const waitSeconds = await this.recognizer.getVadEndpointWaitSecondsAsync(
          this.stream, activeEpMs / 1000);
        if (this.callbackGate.isClosed()) return;
        if (waitSeconds > 0) {
          this.vadEndpointRecheckSample = this.publicSamplesFed +
            Math.ceil(waitSeconds * ASR_SAMPLE_RATE_HZ);
          return;
        }
        if (!await this.drainSpeakerInferenceAsync()) return;
        if (await this.commitCleanSpeakerTurnAsync(false, false)) return;
        if (this.callbackGate.isClosed()) return;
        this.svSilentDeparturePending = false;
      }
      if (!await this.confirmVadEndpointAsync()) {
        if (!this.callbackGate.isClosed() && this.svEndpointReady) {
          await this.finalizeReadySpeakerEndpointAsync();
        }
        return;
      }
      if (!await this.drainSpeakerInferenceAsync()) return;
      await this.finalizeAnnouncedVadEndpointAsync();
    }
  }

  private async finalizeReadySpeakerEndpointAsync(): Promise<void> {
    if (this.vadEndpointPending) {
      if (!await this.drainSpeakerInferenceAsync()) return;
      await this.finalizeAnnouncedVadEndpointAsync();
    } else {
      await this.triggerSpeakerVadEndpointAsync();
    }
  }

  private async advanceVadGateAsync(rawSamples: Float32Array,
    replay: boolean = false): Promise<VadGateAdvance> {
    const advance = new VadGateAdvance();
    if (this.vad === undefined) return advance;
    const merged = this.vadCarry.length === 0 ? rawSamples :
      concatFloat32([this.vadCarry, rawSamples]);
    let index = 0;
    let anySpeech = false;
    let anySilence = false;
    while (index + this.vadWindowSize <= merged.length) {
      this.vad.acceptWaveform(merged.slice(index, index + this.vadWindowSize));
      this.vadProcessedSamples += this.vadWindowSize;
      while (!this.vad.isEmpty()) {
        // 只需要段的位置与长度，不碰样本。front() 必须构造 Float32Array，而 ArkTS 即使
        // 在尺寸正确的 ArrayBuffer 上也拒绝 napi_create_typedarray（实测 n=42496 /
        // 169984 字节），抛出 "Error: Invalid parameter" 并把整条会话带走。
        const segment = this.vad.frontMeta();
        this.vadLastSpeechEndSample = segment.start + segment.n;
        this.vad.pop();
      }
      if (this.vad.isDetected()) anySpeech = true; else anySilence = true;
      index += this.vadWindowSize;
    }
    this.vadCarry = index < merged.length ? merged.slice(index) : new Float32Array(0);
    const initialSilenceTimedOut = replay ? false :
      this.initialSilenceTracker.observeVad(index, anySpeech);
    if (anySpeech) {
      this.effectiveSpeechBuffer.confirmSpeech();
      const notifySpeechBegin = !this.vadSpeechActive;
      this.vadSpeechActive = true;
      this.trailingSilenceMs = 0;
      this.vadEndpointRecheckSample = 0;
      if (!replay && notifySpeechBegin && this.lastPartialText.length === 0) this.partialPreview?.start();
      if (!replay && notifySpeechBegin && !this.callbackGate.invoke((): void => {
        this.callback.onSpeechBegin?.();
      })) return advance;
    } else if (!replay && initialSilenceTimedOut) {
      // Do not commit timeout yet. The current boundary slice has advanced the sample clock but has
      // not reached ASR. feedChunkAndDecodeAsync feeds it next so text/token evidence from that exact
      // slice permanently disarms vadBegin before the timeout decision is confirmed.
      advance.initialSilenceTimedOut = true;
    } else if (anySilence && this.vadSpeechActive) {
      // Native segment.end excludes its silence-confirmation window. Include it in vadEnd.
      this.trailingSilenceMs = this.vadLastSpeechEndSample >= 0 ?
        (this.vadProcessedSamples - this.vadLastSpeechEndSample) * 1000 / ASR_SAMPLE_RATE_HZ :
        this.trailingSilenceMs + index * 1000 / ASR_SAMPLE_RATE_HZ;
      // 语音结束已由 VAD 定下，后面只会再来静音：现在就起整句 final 嵌入，端点时直接消费。
      this.maybeSpeculateFinalSpeakerScore();
      const activeEpMs = this.sessionConfig.endpointSilenceMs ??
        this.config.vadConfig.activeEndpointSilenceMs;
      if (activeEpMs > 0 && this.trailingSilenceMs >= activeEpMs && !this.vadEndpointPending &&
        this.publicSamplesFed >= this.vadEndpointRecheckSample) {
        // Candidate only: this slice has not reached ASR yet. Announce the
        // endpoint only after current PCM and pending native speech agree.
        advance.vadEndpoint = true;
        return advance;
      }
    }
    return advance;
  }

  private async confirmVadEndpointAsync(): Promise<boolean> {
    // A native endpoint may already have been announced while decoding this slice.
    if (this.vadEndpointPending) return true;
    const activeEpMs = this.sessionConfig.endpointSilenceMs ?? this.config.vadConfig.activeEndpointSilenceMs;
    const waitSeconds = await this.recognizer.getVadEndpointWaitSecondsAsync(this.stream, activeEpMs / 1000);
    if (this.callbackGate.isClosed()) return false;
    if (waitSeconds > 0) {
      this.vadEndpointRecheckSample = this.publicSamplesFed + Math.ceil(waitSeconds * ASR_SAMPLE_RATE_HZ);
      return false;
    }
    this.vadSpeechActive = false;
    this.trailingSilenceMs = 0;
    Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=vad-active ` +
      `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
      `utterancePcmBytes=${this.pcmBytesAccepted} vadSamples=${this.vadProcessedSamples} ` +
      `speechEndSample=${this.vadLastSpeechEndSample} ` +
      `lastDecodeStartedAtMs=${this.lastDecodeStartedAtMs} ` +
      `lastDecodeFinishedAtMs=${this.lastDecodeFinishedAtMs}`);
    this.endpointAtMs = Date.now();
    if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return false;
    this.pendingVadStopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
    this.vadEndpointPending = true;
    return true;
  }

  private hasCurrentStreamAsrEvidence(): boolean {
    if (this.recognizer === undefined || this.stream === undefined) return true;
    const current = this.recognizer.getResult(this.stream);
    return current.text.length > 0 || current.tokens.length > 0;
  }

  private async prepareVadEndpointSpeakerScoreAsync(): Promise<boolean> {
    while (!this.callbackGate.isClosed()) {
      if ((!this.targetSpeakerEnabled && !this.speakerVadEnabled) ||
        this.svSpeakerScorePrepared) return true;
      const generation = this.speakerInferenceLane.generation();
      this.svSpeakerScorePrepared = true;
      const samples = this.finalSpeakerScoreSamples();
      if (samples.length === 0) return true;
      const score = await this.takeOrComputeFinalSpeakerScoreAsync(samples, generation);
      if (this.callbackGate.isClosed()) return false;
      if (this.speakerInferenceLane.isCurrent(generation)) {
        this.svCleanPrefixSpeakerScore = score;
        return true;
      }
      // A live setSpeakerVadEnabled() reset invalidated this score and cleared the prepared flag.
      // Re-evaluate under the new generation so dispatchFinal never falls back to synchronous ONNX.
    }
    return false;
  }

  /**
   * 回退评分 PCM 里位于最后一次 VAD 语音结束之后的样本数；没有 VAD 语音结束证据时为 -1。
   * 取"语音结束后又喂进 VAD 的样本数（含尚未成窗的 carry）"这个差值而不是绝对位置：回退缓冲
   * 与 VAD 时钟的起点并不总对齐（非机主重启只清缓冲不清 VAD；真机 ENDPOINT 日志里见过
   * utterancePcm 110720 对 vadSamples 82432），差值对调用方分块方式也不敏感。
   */
  private finalSpeakerTrailingSamples(): number {
    if (this.vad === undefined || this.vadLastSpeechEndSample < 0) return -1;
    return Math.max(0, this.vadProcessedSamples - this.vadLastSpeechEndSample) + this.vadCarry.length;
  }

  /**
   * final 分数所用的整句 PCM：回退缓冲截到最后一次 VAD 语音结束。vadEnd 的尾部静音只是端点
   * 判据，不是说话人证据——同一句话配 800 还是 1600 的 vadEnd 不该得到不同的 speakerSimilarity
   * （实测静音把机主窗口从 0.545 稀释到 -0.072），而 0.45 下沿本来就是在干净切段上标定的
   * （fab43be7）。截完为空而缓冲非空时退回整段：有 ASR 文本的句子必须用真实 PCM 尝试评分，
   * 不能因边界缺失而省略分数。准备路径与 dispatchFinal 的未准备路径都必须经由这里，否则
   * 两条路会发布不同的分数。
   */
  private finalSpeakerScoreSamples(): Float32Array {
    const trailing = this.finalSpeakerTrailingSamples();
    if (trailing < 0) return this.speakerPcmBuffers.fallbackSamples();
    const bounded = this.speakerPcmBuffers.fallbackSpeechSamples(trailing);
    return bounded.length > 0 ? bounded : this.speakerPcmBuffers.fallbackSamples();
  }

  // 每个 VAD 语音结束只投机一次；语音续上再结束会产生新的结束样本，自然再起一次。
  private maybeSpeculateFinalSpeakerScore(): void {
    if ((!this.targetSpeakerEnabled && !this.speakerVadEnabled) ||
      this.targetExtractor === undefined || this.callbackGate.isClosed()) return;
    if (this.vadLastSpeechEndSample < 0 ||
      this.vadLastSpeechEndSample === this.svSpeculativeSpeechEndSample) return;
    const samples = this.finalSpeakerScoreSamples();
    if (samples.length === 0) return;
    this.svSpeculativeSpeechEndSample = this.vadLastSpeechEndSample;
    this.svSpeculativeScoreEpoch = this.speakerPcmBuffers.fallbackEpoch();
    this.svSpeculativeScoreLength = samples.length;
    this.svSpeculativeScoreGeneration = this.speakerInferenceLane.generation();
    this.svSpeculativeScoreTask = this.runSpeculativeFinalScoreAsync(samples);
  }

  private async runSpeculativeFinalScoreAsync(samples: Float32Array): Promise<number | undefined> {
    this.svSpeculativeScorePending += 1;
    const generation = this.svSpeculativeScoreGeneration;
    try {
      // 若滑窗声纹推理正在跑，先等当前跳完成再启动整句投机嵌入，避免两路 8 线程 ONNX
      // 并发争抢同一 extractor 线程池引发 5x 延迟尖峰（缺陷 #98）。
      if (this.svInferenceLoopActive) {
        await this.speakerInferenceLane.drain(generation);
        if (this.callbackGate.isClosed() || !this.speakerInferenceLane.isCurrent(generation)) {
          return undefined;
        }
      }
      const startedAtMs = Date.now();
      const score = await this.scoreSamplesAsync(samples, true);
      Logger.metric(`kind=SPEAKER_FINAL_SCORE sessionId=${this.sessionId} phase=speculated ` +
        `pcmMs=${Math.round(samples.length * 1000 / ASR_SAMPLE_RATE_HZ)} ` +
        `inferMs=${Date.now() - startedAtMs}`);
      return score;
    } catch (e) {
      // 失败只让投机失效；端点按原路径现算，异常语义与改动前一致。
      this.svSpeculativeScoreLength = -1;
      Logger.w(`session ${this.sessionId} speculative final speaker score failed: ${e}`);
      return undefined;
    } finally {
      this.svSpeculativeScorePending -= 1;
      this.releaseStreamIfClosed();
    }
  }

  private async takeOrComputeFinalSpeakerScoreAsync(samples: Float32Array,
    generation: number): Promise<number | undefined> {
    const task = this.svSpeculativeScoreTask;
    const hit = task !== undefined &&
      this.svSpeculativeScoreEpoch === this.speakerPcmBuffers.fallbackEpoch() &&
      this.svSpeculativeSpeechEndSample === this.vadLastSpeechEndSample &&
      this.svSpeculativeScoreLength === samples.length &&
      this.svSpeculativeScoreGeneration === generation;
    this.svSpeculativeScoreTask = undefined;
    this.svSpeculativeScoreLength = -1;
    const waitStartedMs = Date.now();
    const score = hit ? await task : await this.scoreSamplesAsync(samples, true);
    Logger.metric(`kind=SPEAKER_FINAL_SCORE sessionId=${this.sessionId} ` +
      `phase=${hit ? 'consumed' : 'fresh'} ` +
      `pcmMs=${Math.round(samples.length * 1000 / ASR_SAMPLE_RATE_HZ)} ` +
      `trailingMs=${Math.round(Math.max(0, this.finalSpeakerTrailingSamples()) * 1000 / ASR_SAMPLE_RATE_HZ)} ` +
      `waitMs=${Date.now() - waitStartedMs}`);
    return score;
  }

  private finalizeAnnouncedVadEndpoint(): void {
    this.vadEndpointPending = false;
    const stopAtEndpoint = this.pendingVadStopAtEndpoint;
    this.pendingVadStopAtEndpoint = false;
    if (this.svEndpointReady && this.svRejectCurrentUtterance && this.svPendingSplit === undefined) {
      this.svPrecededByRejectedUtterance = true;
      const rejected = new AsrResult();
      rejected.speakerScore = this.lastSpeakerVadScore;
      rejected.isTargetSpeaker = false;
      rejected.isLast = stopAtEndpoint;
      this.callbackGate.invoke((): void => { this.callback.onFinalRejected?.(rejected); });
      if (stopAtEndpoint) this.notifyStopped(); else this.restartStreamAfterUtterance('vad-speaker-rejected');
    } else if ((this.svEndpointReady || this.svPendingSplit !== undefined) &&
      this.commitCleanSpeakerTurn(stopAtEndpoint, true)) {
      return;
    } else {
      this.dispatchFinal(true, 0, stopAtEndpoint);
      if (this.callbackGate.isClosed()) return;
      if (stopAtEndpoint) this.notifyStopped(); else this.finishUtterance(true, 'vad-active-endpoint');
    }
    if (!this.callbackGate.isClosed()) this.resetVadGateState();
  }

  private async finalizeAnnouncedVadEndpointAsync(decodeDurationMs: number = 0): Promise<void> {
    this.vadEndpointPending = false;
    const stopAtEndpoint = this.pendingVadStopAtEndpoint;
    this.pendingVadStopAtEndpoint = false;
    const nativeEndpointTransition = this.pendingNativeEndpointTransition;
    this.pendingNativeEndpointTransition = undefined;
    if (this.svEndpointReady && this.svRejectCurrentUtterance && this.svPendingSplit === undefined) {
      this.svPrecededByRejectedUtterance = true;
      const rejected = new AsrResult();
      rejected.speakerScore = this.lastSpeakerVadScore;
      rejected.isTargetSpeaker = false;
      rejected.isLast = stopAtEndpoint;
      this.callbackGate.invoke((): void => { this.callback.onFinalRejected?.(rejected); });
      if (stopAtEndpoint) {
        this.notifyStopped();
      } else {
        this.restartRejectedSpeakerTurn('vad-speaker-rejected');
      }
      return;
    } else {
      // 整句回退分数必须排在干净切分之后。它是对 fallbackSamples() 的一次嵌入（整句；
      // 手机 80 实测 5 s 整句约 236 ms），而这一句到底发布整句还是只发布机主前缀，要等
      // 切分结论才知道。抢在前面算有两个后果：这次嵌入白压在 endpoint→final 的关键路径上
      // （缺陷 #98 实测该句 1212 → 984 ms，由此进入 1000 ms 门槛内）；并且它会置上
      // svSpeakerScorePrepared，让 commitCleanSpeakerTurnAsync 跳过
      // computeCleanPrefixSpeakerScoreAsync——机主前缀于是带着"前缀+非机主后缀"的混合
      // 分数发布出去。切分提交时前缀分数与前缀解码并行，拿不到切分时才在 dispatchFinal
      // 之前补算，两条路都不进同步 ONNX。
      if ((this.svEndpointReady || this.svSilentDeparturePending || this.svPendingSplit !== undefined) &&
        await this.commitCleanSpeakerTurnAsync(stopAtEndpoint, true)) return;
      // A supported live Speaker VAD reset can invalidate clean-turn work while it is awaiting
      // native inference. Re-prepare under the new generation before falling back to the full final.
      if ((stopAtEndpoint || this.hasCurrentStreamAsrEvidence()) &&
        !await this.prepareVadEndpointSpeakerScoreAsync()) return;
      this.dispatchFinal(true, decodeDurationMs, stopAtEndpoint);
      if (this.callbackGate.isClosed()) return;
      if (stopAtEndpoint) {
        this.notifyStopped();
      } else if (nativeEndpointTransition === NativeEndpointTransition.NATIVE_CHECKPOINT) {
        this.commitRule3Segment('native-rule3-continuation');
      } else {
        this.finishUtterance(true, nativeEndpointTransition === undefined ?
          'vad-active-endpoint' : 'native-endpoint');
      }
    }
    if (!this.callbackGate.isClosed()) this.resetVadGateState();
  }

  // Acoustic activity only grants one bounded confirmation window. At its boundary, flush ASR to
  // distinguish delayed real speech from noise; real text is emitted as a non-last final.
  private probeInitialSpeechAtTimeout(): boolean {
    const decodeStartMs = Date.now();
    this.appendFinalTailSilence();
    this.stream.inputFinished();
    while (this.recognizer.isReady(this.stream)) this.recognizer.decode(this.stream);
    const hasEvidence = this.dispatchFinal(false, Date.now() - decodeStartMs);
    if (!this.callbackGate.isClosed()) {
      this.finishUtterance(true);
      this.resetVadGateState();
    }
    return hasEvidence;
  }

  private async probeInitialSpeechAtTimeoutAsync(): Promise<boolean> {
    this.appendFinalTailSilence();
    this.stream.inputFinished();
    const decodeDurationMs = await this.recognizer.decodeAsync(this.stream);
    if (this.callbackGate.isClosed()) return false;
    await this.prepareVadEndpointSpeakerScoreAsync();
    if (this.callbackGate.isClosed()) return false;
    const hasEvidence = this.dispatchFinal(false, decodeDurationMs);
    if (!this.callbackGate.isClosed()) {
      this.finishUtterance(true);
      this.resetVadGateState();
    }
    return hasEvidence;
  }

  // VAD detected enough trailing silence: cut the utterance now and start the next one on a fresh
  // stream (Android parity), then resync the VAD/speaker gate. No inputFinished is used here, which
  // is the verified-safe native ordering on Harmony.
  private triggerVadActiveEndpoint(): void {
    Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=vad-active ` +
      `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
      `utterancePcmBytes=${this.pcmBytesAccepted}`);
    this.endpointAtMs = Date.now();
    if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return;
    const stopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
    this.dispatchFinal(true, 0, stopAtEndpoint);
    if (this.callbackGate.isClosed()) return;
    if (stopAtEndpoint) {
      this.notifyStopped();
      return;
    }
    this.finishUtterance(true, 'vad-active-endpoint');
    if (this.callbackGate.isClosed()) return;
    this.resetVadGateState();
  }

  // Restarting endpoints start a fresh stream, including endpoints whose native result is empty.
  // Empty, silence, Rule1 and Rule2 endpoints always rebuild the stream. Retaining their stale
  // encoder cache can keep later real speech tokenless. Rule3 continuation uses the dedicated
  // native checkpoint above and never enters this generic reset path.
  private finishUtterance(restart: boolean, reason: string = 'final'): void {
    this.partialPreview?.stop();
    if (!restart) {
      if (!this.callbackGate.isClosed()) this.recognizer.reset(this.stream);
      this.streamStartSample = this.publicSamplesFed;
      this.resetStablePrefixSchedule();
      this.speculativeTimestampsSnapshot = [];
      Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} action=soft-reset ` +
        `reason=${reason} streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes}`);
      this.lastPartialText = '';
      this.recognizerResetGeneration += 1;
      return;
    }
    this.restartStreamAfterUtterance(reason);
    this.recognizerResetGeneration += 1;
  }

  private commitRule3Segment(reason: string): void {
    if (this.callbackGate.isClosed()) return;
    if (!this.recognizer.commitRule3Segment(this.stream)) {
      Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} ` +
        `action=native-checkpoint-rejected reason=${reason} ` +
        `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes}`);
      this.restartStreamAfterUtterance(`${reason}-checkpoint-rejected`);
      this.recognizerResetGeneration += 1;
      return;
    }
    // Native CommitRule3Segment calls s->Reset(), restarting segment timestamps at 0.
    this.streamStartSample = this.publicSamplesFed;
    this.resetStablePrefixSchedule();
    Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} action=native-checkpoint ` +
      `reason=${reason} streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes}`);
    this.lastPartialText = '';
    this.speculativeTimestampsSnapshot = [];
    this.recognizerResetGeneration += 1;
  }

  private restartStreamAfterUtterance(reason: string = 'endpoint'): void {
    if (this.callbackGate.isClosed()) return;
    this.hardRestartStream(reason);
    this.lastPartialText = '';
  }

  private hardRestartStream(reason: string): void {
    if (this.callbackGate.isClosed()) return;
    try {
      const next = this.recognizer.createStream();
      const previous = this.stream;
      const previousGeneration = this.streamGeneration;
      this.stream = next;
      this.streamGeneration += 1;
      this.streamStartSample = this.publicSamplesFed;
      this.resetStablePrefixSchedule();
      this.speculativeTimestampsSnapshot = [];
      previous.close();
      Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} action=hard-restart ` +
        `reason=${reason} fromGeneration=${previousGeneration} toGeneration=${this.streamGeneration} ` +
        `totalPcmBytes=${this.totalPcmBytes}`);
      // recognizer 已在创建时预热,新 stream 复用暖模型,无需再逐次预热。
    } catch (e) {
      // If rebuilding fails, fall back to a soft reset so the session keeps running.
      if (!this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(AsrErrorCode.NATIVE_CRASH, `hardRestartStream: ${e}`));
      })) return;
      this.recognizer.reset(this.stream);
      this.streamStartSample = this.publicSamplesFed;
      this.speculativeTimestampsSnapshot = [];
      Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} action=soft-reset-fallback ` +
        `reason=${reason} streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes}`);
    }
    this.lastPartialText = '';
  }

  private resetVadGateState(): void {
    this.vad?.reset();
    this.vadProcessedSamples = 0;
    this.vadLastSpeechEndSample = -1;
    this.svSpeculativeSpeechEndSample = -1;
    this.svSpeculativeScoreLength = -1;
    this.svSpeculativeScoreTask = undefined;
    this.vadEndpointPending = false;
    this.pendingVadStopAtEndpoint = false;
    this.pendingNativeEndpointTransition = undefined;
    this.vadEndpointRecheckSample = 0;
    this.vadSpeechActive = false;
    this.trailingSilenceMs = 0;
    this.vadCarry = new Float32Array(0);
    this.resetSpeakerVadState();
  }

  private resetStablePrefixSchedule(): void {
    this.stablePrefixPcmBytes = 0;
    const intervalSec = this.config.endpointRules.rule3MinUtteranceLengthSec < 0 ?
      LONG_FORM_STABLE_PREFIX_INTERVAL_SEC : 0;
    this.nextStablePrefixCheckBytes = intervalSec > 0 ?
      Math.round(intervalSec * PCM16_BYTES_PER_SECOND) : Number.MAX_SAFE_INTEGER;
  }

  private maybeCommitStablePrefix(): void {
    if (this.stablePrefixPcmBytes < this.nextStablePrefixCheckBytes ||
      this.callbackGate.isClosed()) return;
    const committed = this.recognizer.commitStablePrefix(this.stream);
    if (committed) {
      Logger.metric(`kind=STREAM_TRANSITION sessionId=${this.sessionId} ` +
        `action=stable-prefix-commit streamGeneration=${this.streamGeneration} ` +
        `totalPcmBytes=${this.totalPcmBytes}`);
      this.stablePrefixPcmBytes = 0;
      this.nextStablePrefixCheckBytes =
        LONG_FORM_STABLE_PREFIX_INTERVAL_SEC * PCM16_BYTES_PER_SECOND;
      return;
    }
    this.nextStablePrefixCheckBytes = this.stablePrefixPcmBytes + STABLE_PREFIX_RETRY_BYTES;
  }

  private feedRecognizer(samples: Float32Array, isFinal: boolean): void {
    const wave: Samples = { samples: samples, sampleRate: 16000 } as Samples;
    this.stream.acceptWaveform(wave);
    this.stablePrefixPcmBytes += samples.length * 2;
    this.drain(isFinal);
  }

  private async feedRecognizerAsync(samples: Float32Array, isFinal: boolean): Promise<void> {
    const wave: Samples = { samples: samples, sampleRate: 16000 } as Samples;
    this.stream.acceptWaveform(wave);
    this.stablePrefixPcmBytes += samples.length * 2;
    await this.drainAsync(isFinal);
  }

  private flushAdaptiveFinalTail(stream: OnlineStream = this.stream,
    scope: string = 'session', minimumPaddingMs: number = 0): number {
    const flushStartMs = Date.now();
    const planner = new FinalTailFlushPlanner(
      FINAL_TAIL_STEP_MS, FINAL_TAIL_SILENCE_MS, FINAL_TAIL_REQUIRED_DECODES,
      FINAL_TAIL_SINGLE_DECODE_MIN_PADDING_MS, minimumPaddingMs);
    let decodeDurationMs = 0;
    while (!planner.isComplete()) {
      if (this.recognizer.isReady(stream)) {
        const decodeStartMs = Date.now();
        this.recognizer.decode(stream);
        decodeDurationMs += Date.now() - decodeStartMs;
        planner.recordDecode();
        continue;
      }
      const paddingMs = planner.nextPaddingMs();
      if (paddingMs <= 0) break;
      this.appendFinalTailSilence(paddingMs, stream);
      planner.recordPadding(paddingMs);
    }
    Logger.metric(`kind=FINAL_TAIL sessionId=${this.sessionId} scope=${scope} ` +
      `paddingMs=${planner.paddingDurationMs()} ` +
      `decodeOpportunities=${planner.decodeOpportunities()} ` +
      `decodeDurationMs=${decodeDurationMs} elapsedMs=${Date.now() - flushStartMs} ` +
      `singleDecode=${planner.decodeOpportunities() === 1} ` +
      `fallback=${planner.usedFallback()}`);
    return decodeDurationMs;
  }

  private async flushAdaptiveFinalTailAsync(stream: OnlineStream = this.stream,
    scope: string = 'session', minimumPaddingMs: number = 0): Promise<number> {
    const flushStartMs = Date.now();
    const planner = new FinalTailFlushPlanner(
      FINAL_TAIL_STEP_MS, FINAL_TAIL_SILENCE_MS, FINAL_TAIL_REQUIRED_DECODES,
      FINAL_TAIL_SINGLE_DECODE_MIN_PADDING_MS, minimumPaddingMs);
    let decodeDurationMs = 0;
    while (!planner.isComplete() && !this.callbackGate.isClosed()) {
      if (this.recognizer.isReady(stream)) {
        decodeDurationMs += await this.recognizer.decodeOneAsync(stream);
        planner.recordDecode();
        continue;
      }
      const paddingMs = planner.nextPaddingMs();
      if (paddingMs <= 0) break;
      this.appendFinalTailSilence(paddingMs, stream);
      planner.recordPadding(paddingMs);
    }
    Logger.metric(`kind=FINAL_TAIL sessionId=${this.sessionId} scope=${scope} ` +
      `paddingMs=${planner.paddingDurationMs()} ` +
      `decodeOpportunities=${planner.decodeOpportunities()} ` +
      `decodeDurationMs=${decodeDurationMs} elapsedMs=${Date.now() - flushStartMs} ` +
      `singleDecode=${planner.decodeOpportunities() === 1} ` +
      `fallback=${planner.usedFallback()}`);
    return decodeDurationMs;
  }

  private appendFinalTailSilence(durationMs: number = FINAL_TAIL_SILENCE_MS,
    stream: OnlineStream = this.stream): void {
    const n = Math.max(0, Math.round(ASR_SAMPLE_RATE_HZ * durationMs / 1000));
    if (n === 0) return;
    const wave: Samples = { samples: new Float32Array(n), sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
    stream.acceptWaveform(wave);
  }

  private applyTargetSpeaker(result: AsrResult, samples: Float32Array): void {
    const config = this.config.targetSpeaker;
    const extractor = this.targetExtractor;
    const targetSpeaker = this.targetSpeaker;
    if (config === undefined || extractor === undefined || targetSpeaker === undefined) return;
    const winSamples = this.speakerScoringWindowSamples();
    if (samples.length > winSamples) {
      const score = this.scoreSamples(samples, true);
      if (score === undefined) {
        this.callbackGate.invoke((): void => {
          this.callback.onDebug?.(
            `speaker score unavailable: extractor-not-ready pcmMs=${Math.round(
              samples.length * 1000 / ASR_SAMPLE_RATE_HZ)}`);
        });
        return;
      }
      result.speakerScore = score;
      result.isTargetSpeaker = score >= config.threshold;
      return;
    }
    const cached = this.speakerWindowMemo.lookup(samples, 0, samples.length);
    if (cached !== undefined) {
      const score = this.targetSimilarity(cached, targetSpeaker, true);
      result.speakerScore = score;
      result.isTargetSpeaker = score >= config.threshold;
      return;
    }
    const stream = extractor.createStream();
    try {
      const wave: Samples = { samples: samples, sampleRate: 16000 } as Samples;
      stream.acceptWaveform(wave);
      if (!extractor.isReady(stream)) {
        this.callbackGate.invoke((): void => {
          this.callback.onDebug?.(
            `speaker score unavailable: extractor-not-ready pcmMs=${Math.round(
              samples.length * 1000 / ASR_SAMPLE_RATE_HZ)}`);
        });
        return;
      }
      const embedding = extractor.compute(stream);
      this.speakerWindowMemo.put(samples, embedding, 0, samples.length);
      const score = this.targetSimilarity(embedding, targetSpeaker, true);
      result.speakerScore = score;
      result.isTargetSpeaker = score >= config.threshold;
    } finally {
      stream.close();
    }
  }

  // Realtime Speaker VAD over the current utterance tail (Android-aligned two-phase machine):
  // phase 1 confirm the target appears; phase 2 once confirmed, cut early when the target leaves
  // (consecutive windows below threshold). Scored every hop while the utterance is long enough.
  private maybeTriggerSpeakerVadEndpoint(samplesInChunk: number): boolean {
    if (!this.speakerVadEnabled) return false;
    const sv = this.effectiveSpeakerVad();
    if (sv === undefined) return false;
    const scheduler = this.speakerVadScoreScheduler(sv);
    if (!scheduler.observe(samplesInChunk)) return false;
    if (this.svTurnFailOpen) return false;
    if (this.targetExtractor === undefined || this.targetSpeaker === undefined) return false;
    const winSamples = Math.max(1, Math.round(sv.winSec * 16000));

    const scoreStartMs = Date.now();
    const score = this.scoreSamples(this.speakerPcmBuffers.speakerVadTail(winSamples));
    if (score === undefined) return false;
    const scoreElapsedMs = Date.now() - scoreStartMs;
    const finalizer = this.speakerTurnFinalizer(sv);
    const state = finalizer.observeScore(
      scheduler.totalSamples(), score, sv.threshold, this.speakerVadSpeechWasActive());
    this.syncSpeakerTurnState(finalizer);
    const windowMs = Math.max(1, sv.winSec * 1000);
    Logger.metric(`kind=SPEAKER_VAD sessionId=${this.sessionId} speaker_vad state=${state} ` +
      `score=${score.toFixed(3)} threshold=${sv.threshold.toFixed(2)} inferMs=${scoreElapsedMs} ` +
      `rtf=${(scoreElapsedMs / windowMs).toFixed(3)} confirmed=${this.svTargetConfirmed} ` +
      `below=${this.svBelowCount} endSample=${scheduler.totalSamples()}`);
    if (state === 'pre-target') {
      this.discardPreparedSpeakerTurnPrefix();
      this.vadSpeechActive = false;
      this.trailingSilenceMs = 0;
      this.triggerSpeakerVadEndpoint();
      return true;
    }
    if (state === 'target-active' || state === 'target-confirmed') {
      this.discardPreparedSpeakerTurnPrefix();
      if (state === 'target-confirmed' && this.svTargetPublishedInSession && this.vadSpeechActive) {
        const arrival = finalizer.resolveArrival(
          Math.round(ASR_SAMPLE_RATE_HZ * ARRIVAL_MIN_PREFIX_SPEECH_SEC),
          Math.round(ASR_SAMPLE_RATE_HZ * ARRIVAL_MIN_PREFIX_SPEECH_NO_VALLEY_SEC),
          this.svPrecededByRejectedUtterance);
        if (arrival !== undefined) {
          this.svPendingSplit = arrival;
          this.svRejectCurrentUtterance = false;
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=contain-on-arrival ` +
            `cutSample=${arrival.cutSample} reason=${finalizer.lastResolutionReason()}`);
          this.vadSpeechActive = false;
          this.trailingSilenceMs = 0;
          this.triggerSpeakerVadEndpoint();
          return true;
        }
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=arrival-kept ` +
          `reason=${finalizer.lastResolutionReason()}`);
      }
    } else if ((state === 'below' || state === 'departure') && this.vadSpeechActive) {
      this.prepareSpeakerTurnPrefix(finalizer);
    }
    if (state === 'departure' && this.vadSpeechActive) {
      let split = this.resolveSpeakerTurnSplit(finalizer, sv);
      if (split === undefined && finalizer.needsMoreContext()) {
        if (this.svContextWaitStartedSample < 0) {
          this.svContextWaitStartedSample = scheduler.totalSamples();
        }
        const waitedSamples = scheduler.totalSamples() - this.svContextWaitStartedSample;
        if (finalizer.lastResolutionReason() === 'diarizer-loading') {
          if (waitedSamples < scheduler.hopSamples * 4) {
            Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=await-model ` +
              `waitedSamples=${waitedSamples}`);
            return false;
          }
          this.speakerTurnSegmenterUnavailable = true;
          this.speakerTurnSegmenterLoad = undefined;
          Logger.w('speaker diarizer did not become ready; using acoustic resolver');
          split = this.resolveSpeakerTurnSplit(finalizer, sv);
        }
        if (waitedSamples < scheduler.hopSamples * 2) {
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=await-context ` +
            `waitedSamples=${waitedSamples} reason=${finalizer.lastResolutionReason()}`);
          return false;
        }
      }
      if (split === undefined) {
        const unresolvedReason = finalizer.lastResolutionReason();
        const containmentSupported = this.canContainSpeakerTurn(unresolvedReason);
        split = this.resolveSpeakerTurnContainment(finalizer, unresolvedReason);
        if (split === undefined) {
          this.discardPreparedSpeakerTurnPrefix();
          this.svContextWaitStartedSample = -1;
          if (!containmentSupported) {
            this.svTurnFailOpen = true;
            Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-open ` +
              `reason=${unresolvedReason}`);
            return false;
          }
          // A sequential departure is confirmed, but no target-only prefix can be proven. Reject the
          // speculative utterance instead of exposing a known-uncertain target/other mixture.
          this.svRejectCurrentUtterance = true;
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-closed ` +
            `reason=${finalizer.lastResolutionReason()} unresolvedReason=${unresolvedReason}`);
          this.vadSpeechActive = false;
          this.trailingSilenceMs = 0;
          this.triggerSpeakerVadEndpoint();
          return true;
        }
      }
      this.svPendingSplit = split;
      this.prepareCleanPrefixSpeakerScore(split);
      this.svContextWaitStartedSample = -1;
      this.vadSpeechActive = false;
      this.trailingSilenceMs = 0;
      this.triggerSpeakerVadEndpoint();
      return true;
    }
    return false;
  }

  /**
   * 这一跳窗口有没有 VAD 确认的语音。同步与异步两条路必须用同一个表达式：它既进入
   * SpeakerVadInferenceRequest 的不可变证据，也决定低分窗口能不能构成离场（见
   * SpeakerTurnFinalizer.observeScore）。
   */
  private speakerVadSpeechWasActive(): boolean {
    return this.vad?.isDetected() ?? (this.vadSpeechActive || this.vadEndpointPending);
  }

  private enqueueSpeakerVadInference(samplesInChunk: number): void {
    if (!this.speakerVadEnabled || this.svTurnFailOpen) return;
    const sv = this.effectiveSpeakerVad();
    if (sv === undefined) return;
    const scheduler = this.speakerVadScoreScheduler(sv);
    if (!scheduler.observe(samplesInChunk)) return;
    if (this.targetExtractor === undefined || this.targetSpeaker === undefined) {
      this.svDeferredQuietEnd = undefined;
      return;
    }
    const endSample = scheduler.totalSamples();
    const speechWasActive = this.speakerVadSpeechWasActive();
    // Quiet pre-target hops need no ONNX or PCM copy. Their scores would not trigger a quiet
    // endpoint, but the immediately preceding low hop matters at the next speech-bearing deadline.
    if (!this.svTargetConfirmed && !this.svAwaitingTargetAfterDeparture &&
      !speechWasActive && !this.vadSpeechActive &&
      !(this.effectiveSpeechBuffer?.hasVadSpeechEvidence() ?? false)) {
      const current = this.recognizer !== undefined && this.stream !== undefined ?
        this.recognizer.getResult(this.stream) : undefined;
      if (current === undefined || (current.text.length === 0 && current.tokens.length === 0)) {
        this.svDeferredQuietEnd = endSample;
        this.svDeferredQuietPcmEnd = this.speakerPcmBuffers.speakerVadLength();
        return;
      }
    }
    const winSamples = Math.max(1, Math.round(sv.winSec * ASR_SAMPLE_RATE_HZ));
    const deferredEnd = this.svDeferredQuietEnd;
    this.svDeferredQuietEnd = undefined;
    const gap = deferredEnd === undefined ? 0 : endSample - deferredEnd;
    // The capped PCM buffer must have advanced by exactly the same amount as the clock.
    // Otherwise it cannot supply the previous original window. speakerVadTail owns its copy.
    const backfill = deferredEnd !== undefined && this.svDeferredQuietPcmEnd >= winSamples &&
      this.speakerPcmBuffers.speakerVadLength() - this.svDeferredQuietPcmEnd === gap;
    const tail = this.speakerPcmBuffers.speakerVadTail(winSamples + (backfill ? gap : 0));
    const deferred = backfill && deferredEnd !== undefined ?
      new SpeakerVadInferenceRequest(tail.subarray(0, winSamples), deferredEnd, false, true) : undefined;
    const request = new SpeakerVadInferenceRequest(tail.subarray(-winSamples), endSample, speechWasActive);
    if (this.svInferenceLoopActive) {
      if (deferred !== undefined) this.svQueuedInferences.push(deferred);
      this.svQueuedInferences.push(request);
      Logger.metric(`kind=SPEAKER_VAD sessionId=${this.sessionId} decision=queue ` +
        `endSample=${request.endSample} queued=${this.svQueuedInferences.length} ` +
        `pending=${this.speakerInferenceLane.pending()}`);
      return;
    }
    if (deferred !== undefined) this.svQueuedInferences.push(request);
    this.svInferenceLoopActive = true;
    const generation = this.speakerInferenceLane.generation();
    this.speakerInferenceLane.submit(generation, async (): Promise<boolean> => {
      let current = deferred ?? request;
      try {
        while (this.speakerInferenceLane.isCurrent(generation) && !this.svTurnFailOpen) {
          const endpointReady = await this.evaluateSpeakerVadInferenceAsync(
            current, sv, scheduler, generation);
          if (endpointReady || !this.speakerInferenceLane.isCurrent(generation) ||
            this.svTurnFailOpen) return endpointReady;
          const queued = this.svQueuedInferences.shift();
          if (queued === undefined) return false;
          current = queued;
        }
        return false;
      } finally {
        if (this.speakerInferenceLane.isCurrent(generation)) {
          this.svInferenceLoopActive = false;
          this.svQueuedInferences = [];
        }
      }
    }, (_ready: boolean): void => {}, (e: Object): void => {
      if (!this.callbackGate.isClosed()) {
        Logger.w(`speaker inference lane failed: ${e}`);
        this.svTurnFailOpen = true;
      }
    });
  }

  private async evaluateSpeakerVadInferenceAsync(request: SpeakerVadInferenceRequest,
    sv: SpeakerVadConfig, scheduler: SpeakerVadScoreScheduler,
    generation: number): Promise<boolean> {
    const scoreStartedMs = Date.now();
    const score = await this.scoreSamplesAsync(request.samples);
    if (!this.speakerInferenceLane.isCurrent(generation) || this.svTurnFailOpen ||
      score === undefined) return false;
    // A deferred hop had neither VAD nor ASR evidence. Restore only a measured low to the
    // pre-target history; a high on that hop cannot confirm the owner or raise the best score.
    if (request.deferredQuiet && !(score < sv.threshold)) return false;
    const finalizer = this.speakerTurnFinalizer(sv);
    const state = finalizer.observeScore(
      request.endSample, score, sv.threshold, request.speechWasActive);
    this.syncSpeakerTurnState(finalizer);
    const scoreElapsedMs = Date.now() - scoreStartedMs;
    const windowMs = Math.max(1, sv.winSec * 1000);
    Logger.metric(`kind=SPEAKER_VAD sessionId=${this.sessionId} speaker_vad state=${state} ` +
      `score=${score.toFixed(3)} threshold=${sv.threshold.toFixed(2)} inferMs=${scoreElapsedMs} ` +
      `rtf=${(scoreElapsedMs / windowMs).toFixed(3)} confirmed=${this.svTargetConfirmed} ` +
      `below=${this.svBelowCount} endSample=${request.endSample} lane=async`);
    if (state === 'pre-target') {
      if (!request.speechWasActive) {
        // 静音里也会被打成 pre-target（实测分 0.071 恒定），若照样强制端点就会形成
        // "打分→判非机主→硬重启"的死循环：每次重启 2 秒一轮，紧跟着的机主语音被切碎，
        // 只能等 25 秒长句上限才出结果（缺陷 #98）。静音不构成离场。
        this.svEndpointReady = false;
        return false;
      }
      this.svRejectCurrentUtterance = true;
      this.svEndpointReady = true;
      return true;
    }
    if (state === 'target-active' || state === 'target-confirmed') {
      this.svSilentDeparturePending = false;
      this.discardPreparedSpeakerTurnPrefix();
      if (state === 'target-confirmed' && this.svTargetPublishedInSession &&
        (request.speechWasActive || this.vadSpeechActive)) {
        const arrival = finalizer.resolveArrival(
          Math.round(ASR_SAMPLE_RATE_HZ * ARRIVAL_MIN_PREFIX_SPEECH_SEC),
          Math.round(ASR_SAMPLE_RATE_HZ * ARRIVAL_MIN_PREFIX_SPEECH_NO_VALLEY_SEC),
          this.svPrecededByRejectedUtterance);
        if (arrival !== undefined) {
          this.svPendingSplit = arrival;
          this.svRejectCurrentUtterance = false;
          this.svContextWaitStartedSample = -1;
          this.svEndpointReady = true;
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=contain-on-arrival ` +
            `cutSample=${arrival.cutSample} reason=${finalizer.lastResolutionReason()} lane=async`);
          return true;
        }
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=arrival-kept ` +
          `reason=${finalizer.lastResolutionReason()} lane=async`);
      }
    } else if (state === 'below') {
      if (request.speechWasActive) {
        this.startSpeakerTurnPrefixPreparationAsync(finalizer);
      }
    }
    if (state !== 'departure') return false;
    if (!request.speechWasActive) {
      // 这一跳落在静音里。若此前已有一跳低分窗口带 VAD 语音（真的有人接着说话），保留离场
      // 证据交给 vadEnd 后的切分：精化不能挡住剩余静音走到 vadEnd，由
      // finalizeAnnouncedVadEndpointAsync 事后解决，或由下一次起音在接受新分数前解决。
      // 若两跳低分都在静音里，本句根本没有下一个说话人可切分——那只是机主停口后窗口被静音
      // 稀释（实测 0.327 / -0.072），据此切分会把机主句尾切掉（缺陷 #98）。
      this.svSilentDeparturePending = finalizer.hasSpeechBearingLowScore();
      return false;
    }
    let split = await this.resolveSpeakerTurnSplitAsync(
      finalizer, sv, false, (): boolean => this.speakerInferenceLane.isCurrent(generation));
    if (!this.speakerInferenceLane.isCurrent(generation) || this.svTurnFailOpen) return false;
    if (split === undefined && finalizer.needsMoreContext()) {
      if (this.svContextWaitStartedSample < 0) {
        this.svContextWaitStartedSample = request.endSample;
      }
      const waitedSamples = request.endSample - this.svContextWaitStartedSample;
      if (finalizer.lastResolutionReason() === 'diarizer-loading') {
        if (waitedSamples < scheduler.hopSamples * 4) {
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=await-model ` +
            `waitedSamples=${waitedSamples} lane=async`);
          return false;
        }
        this.speakerTurnSegmenterUnavailable = true;
        this.speakerTurnSegmenterLoad = undefined;
        Logger.w('speaker diarizer did not become ready; using acoustic resolver');
        split = await this.resolveSpeakerTurnSplitAsync(
          finalizer, sv, false, (): boolean =>
            this.speakerInferenceLane.isCurrent(generation));
        if (!this.speakerInferenceLane.isCurrent(generation) || this.svTurnFailOpen) return false;
      }
      if (split === undefined && waitedSamples < scheduler.hopSamples * 2) {
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=await-context ` +
          `waitedSamples=${waitedSamples} reason=${finalizer.lastResolutionReason()} lane=async`);
        return false;
      }
    }
    if (split === undefined) {
      const unresolvedReason = finalizer.lastResolutionReason();
      const containmentSupported = this.canContainSpeakerTurn(unresolvedReason);
      split = this.resolveSpeakerTurnContainment(finalizer, unresolvedReason);
      if (split === undefined) {
        this.svContextWaitStartedSample = -1;
        const noSafePrefix = finalizer.lastResolutionReason().startsWith('containment-no-safe-prefix:');
        if (!containmentSupported || noSafePrefix) {
          this.svTurnFailOpen = true;
          this.svEndpointReady = this.vadEndpointPending;
          return this.svEndpointReady;
        }
        this.svRejectCurrentUtterance = true;
        this.svEndpointReady = true;
        return true;
      }
    }
    this.svPendingSplit = split;
    const cleanPrefixScore = await this.computeCleanPrefixSpeakerScoreAsync(split);
    if (!this.speakerInferenceLane.isCurrent(generation)) return false;
    this.svCleanPrefixSpeakerScore = cleanPrefixScore;
    this.svSpeakerScorePrepared = true;
    this.svContextWaitStartedSample = -1;
    this.svEndpointReady = true;
    return true;
  }

  private speakerVadScoreScheduler(config: SpeakerVadConfig): SpeakerVadScoreScheduler {
    const windowSamples = Math.max(1, Math.round(config.winSec * ASR_SAMPLE_RATE_HZ));
    const hopSamples = Math.max(1, Math.round(config.hopSec * ASR_SAMPLE_RATE_HZ));
    const current = this.svScoreScheduler;
    if (current !== undefined &&
      current.windowSamples === windowSamples && current.hopSamples === hopSamples) {
      return current;
    }
    const scheduler = new SpeakerVadScoreScheduler(windowSamples, hopSamples);
    this.svScoreScheduler = scheduler;
    return scheduler;
  }

  private effectiveSpeakerVad(): SpeakerVadConfig | undefined {
    return this.sessionConfig?.speakerVad ?? this.config.targetSpeaker?.speakerVad;
  }

  private triggerSpeakerVadEndpoint(): void {
    Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=speaker-vad ` +
      `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
      `utterancePcmBytes=${this.pcmBytesAccepted}`);
    this.endpointAtMs = Date.now();
    if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return;
    const stopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
    if (this.svRejectCurrentUtterance && this.svPendingSplit === undefined) {
      this.svPrecededByRejectedUtterance = true;
      // Target never showed up in this segment: drop the transcription, surface a rejected result.
      // Rebuild the stream so the rejected (non-target) audio doesn't bias the next utterance.
      const rejected = new AsrResult();
      rejected.speakerScore = this.lastSpeakerVadScore;
      rejected.isTargetSpeaker = false;
      rejected.isLast = stopAtEndpoint;
      if (!this.callbackGate.invoke((): void => {
        this.callback.onFinalRejected?.(rejected);
      })) return;
      if (stopAtEndpoint) {
        if (!this.callbackGate.isClosed()) this.notifyStopped();
        return;
      }
      this.restartStreamAfterUtterance('speaker-vad-rejected');
      if (this.callbackGate.isClosed()) return;
      this.speakerPcmBuffers.clearAll();
      this.effectiveSpeechBuffer.reset();
      this.pcmBytesAccepted = 0;
      this.firstPcmMs = -1;
      this.firstPartialLatencyMs = -1;
    } else {
      if (this.commitCleanSpeakerTurn(stopAtEndpoint, true)) return;
      this.dispatchFinal(true, 0, stopAtEndpoint);
      if (this.callbackGate.isClosed()) return;
      if (stopAtEndpoint) {
        this.notifyStopped();
        return;
      }
      this.restartStreamAfterUtterance('speaker-vad-endpoint');
      if (this.callbackGate.isClosed()) return;
    }
    this.resetVadGateState();
  }

  private emitSpeakerVadEndpoint(): boolean {
    Logger.metric(`kind=ENDPOINT sessionId=${this.sessionId} source=speaker-vad ` +
      `streamGeneration=${this.streamGeneration} totalPcmBytes=${this.totalPcmBytes} ` +
      `utterancePcmBytes=${this.pcmBytesAccepted}`);
    this.endpointAtMs = Date.now();
    return this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); });
  }

  private async triggerSpeakerVadEndpointAsync(): Promise<void> {
    if (this.svRejectCurrentUtterance && this.svPendingSplit === undefined) {
      this.svPrecededByRejectedUtterance = true;
      if (!this.emitSpeakerVadEndpoint()) return;
      const stopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
      const rejected = new AsrResult();
      rejected.speakerScore = this.lastSpeakerVadScore;
      rejected.isTargetSpeaker = false;
      rejected.isLast = stopAtEndpoint;
      if (!this.callbackGate.invoke((): void => {
        this.callback.onFinalRejected?.(rejected);
      })) return;
      if (stopAtEndpoint) {
        if (!this.callbackGate.isClosed()) this.notifyStopped();
        return;
      }
      this.restartRejectedSpeakerTurn('speaker-vad-rejected');
      return;
    } else {
      if (await this.commitCleanSpeakerTurnAsync(false, false)) return;
      if (this.callbackGate.isClosed()) return;
      if (!this.emitSpeakerVadEndpoint()) return;
      const stopAtEndpoint = this.reentryQueue.consumeStopAtEndpoint();
      if (!await this.prepareVadEndpointSpeakerScoreAsync()) return;
      this.dispatchFinal(true, 0, stopAtEndpoint);
      if (this.callbackGate.isClosed()) return;
      if (stopAtEndpoint) {
        this.notifyStopped();
        return;
      }
      this.restartStreamAfterUtterance('speaker-vad-endpoint');
      if (this.callbackGate.isClosed()) return;
    }
    this.resetVadGateState();
  }

  private resetSpeakerVadState(): void {
    this.speakerInferenceLane.invalidate();
    this.svDeferredQuietEnd = undefined;
    this.svInferenceLoopActive = false;
    this.svQueuedInferences = [];
    this.svScoreScheduler?.reset();
    this.svTurnFinalizer?.reset();
    this.svPendingSplit = undefined;
    this.svCleanPrefixSpeakerScore = undefined;
    this.svSpeakerScorePrepared = false;
    this.discardPreparedSpeakerTurnPrefix();
    this.svContextWaitStartedSample = -1;
    this.svTurnFailOpen = false;
    this.svEndpointReady = false;
    this.svSilentDeparturePending = false;
    this.svTargetConfirmed = false;
    this.svBestTargetScore = undefined;
    this.svBelowCount = 0;
    this.svRejectCurrentUtterance = this.svAwaitingTargetAfterDeparture;
    this.lastSpeakerVadScore = undefined;
  }

  private speakerTurnFinalizer(config: SpeakerVadConfig): SpeakerTurnFinalizer {
    if (this.svTurnFinalizer !== undefined) return this.svTurnFinalizer;
    const windowSamples = Math.max(1, Math.round(config.winSec * ASR_SAMPLE_RATE_HZ));
    const hopSamples = Math.max(1, Math.round(config.hopSec * ASR_SAMPLE_RATE_HZ));
    const finalizer = new SpeakerTurnFinalizer(
      ASR_SAMPLE_RATE_HZ, windowSamples, hopSamples, config.consecutiveBelow, UTT_MAX_SAMPLES);
    this.svTurnFinalizer = finalizer;
    return finalizer;
  }

  /** Decode the immutable target prefix while the second low-score window is still arriving. */
  private prepareSpeakerTurnPrefix(finalizer: SpeakerTurnFinalizer): void {
    if (this.svPreparedPrefixStream !== undefined) return;
    const safeEnd = finalizer.safePrefixEndSample();
    if (safeEnd <= 0) return;
    const samples = finalizer.processedSamples();
    if (safeEnd > samples.length) return;
    const stream = this.recognizer.createStream();
    try {
      const wave: Samples = {
        samples: samples.slice(0, safeEnd), sampleRate: ASR_SAMPLE_RATE_HZ
      } as Samples;
      stream.acceptWaveform(wave);
      const started = Date.now();
      while (this.recognizer.isReady(stream)) this.recognizer.decode(stream);
      this.svPreparedPrefixDecodeMs = Date.now() - started;
      this.svPreparedPrefixSamples = safeEnd;
      this.svPreparedPrefixStream = stream;
      Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=prepare-prefix ` +
        `samples=${safeEnd} decodeMs=${this.svPreparedPrefixDecodeMs}`);
    } catch (e) {
      stream.close();
      this.svPreparedPrefixDecodeMs = 0;
      this.svPreparedPrefixSamples = 0;
      Logger.w(`speaker turn prefix preparation failed; using full clean decode: ${e}`);
    }
  }

  /** Start decoding the proven target-only prefix without delaying the remaining turn decision. */
  private startSpeakerTurnPrefixPreparationAsync(finalizer: SpeakerTurnFinalizer): void {
    if (this.svPreparedPrefixStream !== undefined || this.svPreparedPrefixTask !== undefined) return;
    const safeEnd = finalizer.safePrefixEndSample();
    if (safeEnd <= 0) return;
    const samples = finalizer.processedSamples();
    if (safeEnd > samples.length) return;
    const stream = this.recognizer.createStream();
    const wave: Samples = {
      samples: samples.slice(0, safeEnd), sampleRate: ASR_SAMPLE_RATE_HZ
    } as Samples;
    stream.acceptWaveform(wave);
    const generation = this.svPreparedPrefixGeneration + 1;
    this.svPreparedPrefixGeneration = generation;
    this.svPrefixExtensionFrozen = false;
    this.svPreparedPrefixStream = stream;
    this.svPreparedPrefixSamples = safeEnd;
    this.svPreparedPrefixDecodeMs = 0;
    this.svPrefixPreparationPending += 1;
    let task: Promise<void>;
    task = this.recognizer.decodeAsync(stream).then((decodeMs: number): void => {
      if (generation !== this.svPreparedPrefixGeneration || this.callbackGate.isClosed()) {
        stream.close();
        return;
      }
      this.svPreparedPrefixDecodeMs = decodeMs;
      Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=prepare-prefix-async ` +
        `samples=${safeEnd} decodeMs=${decodeMs}`);
    }).catch((e: Object): void => {
      stream.close();
      if (generation === this.svPreparedPrefixGeneration &&
        this.svPreparedPrefixStream === stream) {
        this.svPreparedPrefixStream = undefined;
        this.svPreparedPrefixSamples = 0;
        this.svPreparedPrefixDecodeMs = 0;
      }
      Logger.w(`speaker turn async prefix preparation failed; using full clean decode: ${e}`);
    }).finally((): void => {
      this.svPrefixPreparationPending -= 1;
      const idx = this.svInFlightPrefixTasks.indexOf(task);
      if (idx >= 0) this.svInFlightPrefixTasks.splice(idx, 1);
      if (this.svPreparedPrefixTask === task) this.svPreparedPrefixTask = undefined;
      this.releaseStreamIfClosed();
    });
    this.svInFlightPrefixTasks.push(task);
    this.svPreparedPrefixTask = task;
  }

  /** Extend the prepared stream only to the prefix shared by every boundary being scored. */
  private extendSpeakerTurnPrefixPreparationAsync(finalizer: SpeakerTurnFinalizer): void {
    // 切分已决定：提交路径正在等预解码流归它独占，不能再往同一条流上挂 decodeAsync。
    if (this.svPrefixExtensionFrozen) return;
    const safeEnd = finalizer.candidatePrefixEndSample();
    if (safeEnd <= this.svPreparedPrefixSamples) return;
    // 小于一个完整编码块（640 ms）的微幅扩展几乎解不出新块，但一旦声学精化失败退回保守切分，
    // svPreparedPrefixSamples > safePrefixEndSample 会让整条预解码流作废并从头重解。
    if (safeEnd - this.svPreparedPrefixSamples < Math.round(ASR_SAMPLE_RATE_HZ * 0.64)) return;
    const pending = this.svPreparedPrefixTask;
    if (pending !== undefined) {
      const generation = this.svPreparedPrefixGeneration;
      pending.then((): void => {
        if (generation === this.svPreparedPrefixGeneration && !this.callbackGate.isClosed() &&
          !this.svPrefixExtensionFrozen) {
          this.extendSpeakerTurnPrefixPreparationAsync(finalizer);
        }
      }).catch((_e: Object): void => {});
      return;
    }
    const stream = this.svPreparedPrefixStream;
    if (stream === undefined) return;
    const samples = finalizer.processedSamples();
    if (safeEnd > samples.length) return;
    const wave: Samples = {
      samples: samples.slice(this.svPreparedPrefixSamples, safeEnd),
      sampleRate: ASR_SAMPLE_RATE_HZ
    } as Samples;
    stream.acceptWaveform(wave);
    const generation = this.svPreparedPrefixGeneration;
    this.svPreparedPrefixSamples = safeEnd;
    this.svPrefixPreparationPending += 1;
    let task: Promise<void>;
    task = this.recognizer.decodeAsync(stream).then((decodeMs: number): void => {
      if (generation !== this.svPreparedPrefixGeneration || this.callbackGate.isClosed()) {
        stream.close();
        return;
      }
      this.svPreparedPrefixDecodeMs += decodeMs;
      Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} ` +
        `decision=extend-prefix-async samples=${safeEnd} decodeMs=${decodeMs}`);
    }).catch((e: Object): void => {
      stream.close();
      if (generation === this.svPreparedPrefixGeneration &&
        this.svPreparedPrefixStream === stream) {
        this.svPreparedPrefixStream = undefined;
        this.svPreparedPrefixSamples = 0;
        this.svPreparedPrefixDecodeMs = 0;
      }
      Logger.w(`speaker turn async prefix extension failed; using full clean decode: ${e}`);
    }).finally((): void => {
      this.svPrefixPreparationPending -= 1;
      const idx = this.svInFlightPrefixTasks.indexOf(task);
      if (idx >= 0) this.svInFlightPrefixTasks.splice(idx, 1);
      if (this.svPreparedPrefixTask === task) this.svPreparedPrefixTask = undefined;
      this.releaseStreamIfClosed();
    });
    this.svInFlightPrefixTasks.push(task);
    this.svPreparedPrefixTask = task;
  }

  private discardPreparedSpeakerTurnPrefix(): void {
    this.svPreparedPrefixGeneration += 1;
    this.svPrefixExtensionFrozen = false;
    const stream = this.svPreparedPrefixStream;
    const task = this.svPreparedPrefixTask;
    this.svPreparedPrefixStream = undefined;
    this.svPreparedPrefixSamples = 0;
    this.svPreparedPrefixDecodeMs = 0;
    this.svPreparedPrefixTask = undefined;
    // decodeAsync owns the stream until it settles. Its generation check closes an invalidated
    // in-flight stream; a completed preparation can be closed immediately.
    if (task === undefined) stream?.close();
  }

  /**
   * Speaker similarity is part of the public final, but it does not depend on the clean ASR text.
   * Compute the exact score selection before publishing the endpoint so endpoint-to-final latency is
   * reserved for the unavoidable clean prefix decode. dispatchFinal consumes this value once.
   */
  private prepareCleanPrefixSpeakerScore(split: SpeakerTurnSplit): void {
    this.svCleanPrefixSpeakerScore = undefined;
    this.svSpeakerScorePrepared = false;
    const config = this.config.targetSpeaker;
    if (config === undefined || this.targetExtractor === undefined || this.targetSpeaker === undefined) return;
    const effective = new EffectiveSpeechBuffer(ASR_SAMPLE_RATE_HZ, UTT_MAX_SAMPLES);
    effective.observe(split.prefix);
    effective.confirmSpeech();
    const effectiveSamples = effective.take(true);
    const minimum = Math.round(config.minSegSec * ASR_SAMPLE_RATE_HZ);
    const selection = selectSpeakerScoreSamples(effectiveSamples, split.prefix, minimum, true);
    if (selection.samples.length === 0) return;
    this.svCleanPrefixSpeakerScore = this.scoreSamples(selection.samples, true);
  }

  private async computeCleanPrefixSpeakerScoreAsync(
    split: SpeakerTurnSplit): Promise<number | undefined> {
    const config = this.config.targetSpeaker;
    if (config === undefined || this.targetExtractor === undefined || this.targetSpeaker === undefined) {
      return undefined;
    }
    const effective = new EffectiveSpeechBuffer(ASR_SAMPLE_RATE_HZ, UTT_MAX_SAMPLES);
    effective.observe(split.prefix);
    effective.confirmSpeech();
    const effectiveSamples = effective.take(true);
    const minimum = Math.round(config.minSegSec * ASR_SAMPLE_RATE_HZ);
    const selection = selectSpeakerScoreSamples(effectiveSamples, split.prefix, minimum, true);
    if (selection.samples.length === 0) return undefined;
    return await this.scoreSamplesAsync(selection.samples, true);
  }

  private syncSpeakerTurnState(finalizer: SpeakerTurnFinalizer): void {
    this.svTargetConfirmed = finalizer.isTargetConfirmed();
    this.svBestTargetScore = finalizer.bestTargetScore();
    // 不在这里清 svAwaitingTargetAfterDeparture：finalizer 的 targetSeen 是粘性的，
    // 切分后第一窗若含机主尾巴就会立刻"重新确认"，把待确认状态冲掉，重放段又按宽松门限放行。
    this.svBelowCount = finalizer.consecutiveLowScores();
    this.svRejectCurrentUtterance = finalizer.shouldRejectCurrent() ||
      this.svAwaitingTargetAfterDeparture;
    this.lastSpeakerVadScore = finalizer.lastScore();
  }

  private restartRejectedSpeakerTurn(reason: string): void {
    this.restartStreamAfterUtterance(reason);
    if (this.callbackGate.isClosed()) return;
    // 新流是一次新的进入：旧的"离场后待确认"不能继承，否则机主再说话时仍按严格门限、
    // 永远等不到确认，只能拖到长句上限（缺陷 #98）。重放的尾音会按新证据重新打分，
    // 非机主相似度只有 0.1~0.2，仍会被拒（缺陷 #87 的拦截不被破坏）。
    this.svAwaitingTargetAfterDeparture = false;
    this.resetSpeakerVadState();
    this.speakerPcmBuffers.clearAll();
    this.effectiveSpeechBuffer.reset();
    this.pcmBytesAccepted = 0;
    this.firstPcmMs = -1;
    this.firstPartialLatencyMs = -1;
    this.resetVadGateState();
  }

  private setupEmptyArrivalSuffixStream(speculativeStream: OnlineStream,
    speculativeStreamStartSample: number, split: SpeakerTurnSplit,
    isLast: boolean, endpointTriggered: boolean): boolean | undefined {
    speculativeStream.close();
    let finishSuffix = isLast;
    if (!endpointTriggered) {
      if (!this.emitSpeakerVadEndpoint()) return undefined;
      if (this.reentryQueue.consumeStopAtEndpoint()) finishSuffix = true;
    }
    const suffixStream = this.recognizer.createStream();
    this.stream = suffixStream;
    this.streamStartSample = speculativeStreamStartSample + split.cutSample;
    this.speculativeTimestampsSnapshot = [];
    this.recognizerResetGeneration += 1;
    this.svAwaitingTargetAfterDeparture = false;
    this.resetVadGateState();
    this.speakerPcmBuffers.clearAll();
    this.effectiveSpeechBuffer.reset();
    this.pcmBytesAccepted = split.suffix.length * 2;
    this.firstPcmMs = Date.now();
    this.svRejectCurrentUtterance = false;
    this.svPrecededByRejectedUtterance = false;
    return finishSuffix;
  }

  private commitEmptyArrivalSuffix(speculativeStream: OnlineStream,
    speculativeStreamStartSample: number, split: SpeakerTurnSplit,
    isLast: boolean, endpointTriggered: boolean, finishTriggered: boolean): void {
    const finishFromEndpoint = this.setupEmptyArrivalSuffixStream(
      speculativeStream, speculativeStreamStartSample, split, isLast, endpointTriggered);
    if (finishFromEndpoint === undefined) return;
    const finishSuffix = finishTriggered || finishFromEndpoint;
    if (finishSuffix) {
      this.replaySpeakerSuffixForFinish(split);
    } else {
      this.replaySpeakerSuffix(split);
    }
    if (finishSuffix && !this.callbackGate.isClosed()) {
      const suffixTailDecodeMs = this.flushAdaptiveFinalTail(
        this.stream, 'speaker-suffix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
      this.stream.inputFinished();
      this.drain(true, false, true, suffixTailDecodeMs);
      if (!this.callbackGate.isClosed()) this.notifyStopped();
    }
  }

  private async commitEmptyArrivalSuffixAsync(speculativeStream: OnlineStream,
    speculativeStreamStartSample: number, split: SpeakerTurnSplit,
    isLast: boolean, endpointTriggered: boolean, finishTriggered: boolean): Promise<void> {
    const finishFromEndpoint = this.setupEmptyArrivalSuffixStream(
      speculativeStream, speculativeStreamStartSample, split, isLast, endpointTriggered);
    if (finishFromEndpoint === undefined) return;
    const finishSuffix = finishTriggered || finishFromEndpoint;
    if (finishSuffix) {
      this.replaySpeakerSuffixForFinish(split);
    } else {
      await this.replaySpeakerSuffixAsync(split);
    }
    if (finishSuffix && !this.callbackGate.isClosed()) {
      const suffixTailDecodeMs = await this.flushAdaptiveFinalTailAsync(
        this.stream, 'speaker-suffix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
      this.stream.inputFinished();
      await this.drainFinalWithSpeakerScoreAsync(true, suffixTailDecodeMs);
      if (!this.callbackGate.isClosed()) this.notifyStopped();
    }
  }

  /**
   * Replace a contaminated speculative final with a prefix decoded by a fresh stream, then replay
   * the untouched suffix into another fresh stream. Any failure terminates the exceptional session;
   * a known contaminated result is never used as an error fallback.
   */
  private commitCleanSpeakerTurn(isLast: boolean, endpointTriggered: boolean,
    finishTriggered: boolean = false, atFinish: boolean = false): boolean {
    const config = this.effectiveSpeakerVad();
    const finalizer = this.svTurnFinalizer;
    if (config === undefined || finalizer === undefined) return false;
    let split = this.svPendingSplit ??
      this.resolveSpeakerTurnSplit(finalizer, config, finishTriggered, atFinish);
    this.svPendingSplit = undefined;
    if (split === undefined) {
      const unresolvedReason = finalizer.lastResolutionReason();
      const containmentSupported = this.canContainSpeakerTurn(unresolvedReason);
      split = this.resolveSpeakerTurnContainment(finalizer, unresolvedReason);
      if (split !== undefined) {
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=contain ` +
          `cutSample=${split.cutSample} unresolvedReason=${unresolvedReason}`);
      } else if (containmentSupported &&
        !finalizer.lastResolutionReason().startsWith('containment-no-safe-prefix:')) {
        this.svRejectCurrentUtterance = true;
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-closed ` +
          `reason=${finalizer.lastResolutionReason()} unresolvedReason=${unresolvedReason}`);
        this.callbackGate.invoke((): void => {
          this.callback.onDebug?.(`speaker turn boundary unsafe (${unresolvedReason}); rejecting speculative final`);
        });
        return false;
      }
    }
    if (split === undefined) {
      const reason = finalizer.lastResolutionReason();
      Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-open reason=${reason}`);
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(`speaker turn boundary ambiguous (${reason}); keeping speculative final`);
      });
      return false;
    }
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=split ` +
      `cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()}`);

    const speculativeStream = this.stream;
    const speculativeStreamStartSample = this.streamStartSample;
    let prefixStream: OnlineStream | undefined;
    try {
      const preparedSamples = this.svPreparedPrefixSamples <= split.cutSample ?
        this.svPreparedPrefixSamples : 0;
      const preparedDecodeMs = preparedSamples > 0 ? this.svPreparedPrefixDecodeMs : 0;
      if (preparedSamples > 0) {
        prefixStream = this.svPreparedPrefixStream;
      } else if (this.svPreparedPrefixTask === undefined) {
        // 预解码前缀长于切点时整条作废：当场关掉，不留到会话结束才被回收（P6 收尾残留原生流）。
        this.svPreparedPrefixStream?.close();
      }
      if (prefixStream === undefined) prefixStream = this.recognizer.createStream();
      const activePrefixStream: OnlineStream = prefixStream;
      this.svPreparedPrefixStream = undefined;
      this.svPreparedPrefixSamples = 0;
      this.svPreparedPrefixDecodeMs = 0;
      this.stream = activePrefixStream;
      const decodeStartMs = Date.now();
      if (preparedSamples < split.prefix.length) {
        const prefixWave: Samples = {
          samples: split.processedPrefix.slice(preparedSamples), sampleRate: ASR_SAMPLE_RATE_HZ
        } as Samples;
        activePrefixStream.acceptWaveform(prefixWave);
      }
      this.flushAdaptiveFinalTail(
        prefixStream, 'speaker-prefix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
      prefixStream.inputFinished();
      while (this.recognizer.isReady(prefixStream)) this.recognizer.decode(prefixStream);
      const clean = this.recognizer.getResult(prefixStream);
      if (clean.text.length === 0 && clean.tokens.length === 0) {
        if (!split.prefixIsTarget) {
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=arrival-prefix-empty ` +
            `cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()}`);
          prefixStream.close();
          prefixStream = undefined;
          this.commitEmptyArrivalSuffix(
            speculativeStream, speculativeStreamStartSample, split,
            isLast, endpointTriggered, finishTriggered);
          return true;
        }
        this.fallBackFromEmptyCleanPrefix(prefixStream, speculativeStream, speculativeStreamStartSample, split);
        prefixStream = undefined;
        return false;
      }

      this.speakerPcmBuffers.clearAll();
      this.speakerPcmBuffers.observe(
        split.prefix, true, this.targetSpeakerEnabled || this.speakerVadEnabled);
      this.effectiveSpeechBuffer.reset();
      this.effectiveSpeechBuffer.observe(split.prefix);
      this.effectiveSpeechBuffer.confirmSpeech();
      this.pcmBytesAccepted = split.prefix.length * 2;
      if (split.prefixIsTarget) {
        this.svTargetConfirmed = true;
      }
      this.svRejectCurrentUtterance = false;
      speculativeStream.close();
      // A split discovered only at finish still represents a public utterance boundary. Publish
      // its endpoint before the proven target prefix, and consume a redundant finish requested
      // reentrantly from that callback because this stop operation already owns session shutdown.
      if (finishTriggered && !endpointTriggered) {
        this.endpointAtMs = Date.now();
        if (!this.callbackGate.invoke((): void => { this.callback.onEndpoint?.(); })) return true;
        this.reentryQueue.consumeStopAtEndpoint();
      }
      // Let the replayed non-target suffix own the session's unique last result. Marking the clean
      // prefix last here would stop before the suffix is gated.
      const prefixIsLast = isLast && !finishTriggered;
      this.dispatchFinal(endpointTriggered || finishTriggered,
        preparedDecodeMs + Date.now() - decodeStartMs, prefixIsLast,
        speculativeStreamStartSample + split.cutSample, !split.prefixIsTarget);
      if (this.callbackGate.isClosed()) return true;
      if (prefixIsLast) {
        this.notifyStopped();
        return true;
      }

      const suffixStream = this.recognizer.createStream();
      prefixStream.close();
      prefixStream = undefined;
      this.stream = suffixStream;
      this.streamStartSample = speculativeStreamStartSample + split.cutSample;
      this.speculativeTimestampsSnapshot = [];
      this.recognizerResetGeneration += 1;
      this.svAwaitingTargetAfterDeparture = split.prefixIsTarget;
      this.resetVadGateState();
      this.pcmBytesAccepted = split.suffix.length * 2;
      this.firstPcmMs = Date.now();
      if (split.prefixIsTarget) {
        this.svAwaitingTargetAfterDeparture = true;
        this.svRejectCurrentUtterance = true;
      } else {
        this.svAwaitingTargetAfterDeparture = false;
        this.svRejectCurrentUtterance = false;
        this.svPrecededByRejectedUtterance = false;
        this.speakerPcmBuffers.clearAll();
        this.effectiveSpeechBuffer.reset();
      }
      if (finishTriggered) {
        this.replaySpeakerSuffixForFinish(split);
      } else {
        this.replaySpeakerSuffix(split);
      }
      if (finishTriggered && !this.callbackGate.isClosed()) {
        const suffixTailDecodeMs = this.flushAdaptiveFinalTail(
          this.stream, 'speaker-suffix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
        this.stream.inputFinished();
        this.drain(true, false, true, suffixTailDecodeMs);
        if (!this.callbackGate.isClosed()) this.notifyStopped();
        return true;
      }
      const splitDebugMessage = `speaker turn clean split: cutSample=${split.cutSample} ` +
        `prefix=${split.prefix.length} suffix=${split.suffix.length}`;
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(splitDebugMessage);
      });
      return true;
    } catch (e) {
      if (prefixStream !== undefined) prefixStream.close();
      if (this.stream !== speculativeStream && !this.callbackGate.isClosed()) {
        this.stream = speculativeStream;
        this.streamStartSample = speculativeStreamStartSample;
      }
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(
          AsrErrorCode.DECODE_FAILED, `speaker turn clean re-decode failed: ${e}`));
      });
      this.close();
      return true;
    }
  }

  private async commitCleanSpeakerTurnAsync(isLast: boolean, endpointTriggered: boolean,
    finishTriggered: boolean = false, atFinish: boolean = false): Promise<boolean> {
    const config = this.effectiveSpeakerVad();
    const finalizer = this.svTurnFinalizer;
    if (config === undefined || finalizer === undefined) return false;
    const generation = this.speakerInferenceLane.generation();
    const isCurrent = (): boolean => this.speakerInferenceLane.isCurrent(generation);
    let split = this.svPendingSplit;
    if (split === undefined) {
      split = await this.resolveSpeakerTurnSplitAsync(
        finalizer, config, finishTriggered, isCurrent, atFinish);
      if (this.callbackGate.isClosed()) return true;
      // setSpeakerVadEnabled() is a supported live reset. Its generation change discards this old
      // decision; the caller falls back to the current configuration instead of killing the session.
      if (!isCurrent()) return false;
    }
    this.svPendingSplit = undefined;
    if (split === undefined) {
      const unresolvedReason = finalizer.lastResolutionReason();
      const containmentSupported = this.canContainSpeakerTurn(unresolvedReason);
      split = this.resolveSpeakerTurnContainment(finalizer, unresolvedReason);
      if (split !== undefined) {
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=contain ` +
          `cutSample=${split.cutSample} unresolvedReason=${unresolvedReason}`);
      } else if (containmentSupported &&
        !finalizer.lastResolutionReason().startsWith('containment-no-safe-prefix:')) {
        this.svRejectCurrentUtterance = true;
        Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-closed ` +
          `reason=${finalizer.lastResolutionReason()} unresolvedReason=${unresolvedReason}`);
        this.callbackGate.invoke((): void => {
          this.callback.onDebug?.(`speaker turn boundary unsafe (${unresolvedReason}); rejecting speculative final`);
        });
        return false;
      }
    }
    if (split === undefined) {
      const reason = finalizer.lastResolutionReason();
      Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=fail-open reason=${reason}`);
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(`speaker turn boundary ambiguous (${reason}); keeping speculative final`);
      });
      return false;
    }
    let cleanPrefixScore = this.svCleanPrefixSpeakerScore;
    let cleanPrefixScoreError: Object | undefined;
    let cleanPrefixScoreTask: Promise<void> = Promise.resolve();
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=split ` +
      `cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()}`);

    const speculativeStream = this.stream;
    const speculativeStreamStartSample = this.streamStartSample;
    let prefixStream: OnlineStream | undefined;
    try {
      // 冻结扩展，再把挂在预解码流上的每一个任务（预解码、以及它 resolve 时才续行的延迟扩展）都等完：
      // 只 await 一次时，延迟扩展会在同一 tick 先续行并对同一条流再起一个 decodeAsync，下面的
      // flushAdaptiveFinalTailAsync/decodeAsync 与之并发 → 原生 DecodeOnlineStream 同流并发崩溃（M5）。
      this.svPrefixExtensionFrozen = true;
      while (this.svPreparedPrefixTask !== undefined) await this.svPreparedPrefixTask;
      const preparedSamples = this.svPreparedPrefixSamples <= split.cutSample ?
        this.svPreparedPrefixSamples : 0;
      const preparedDecodeMs = preparedSamples > 0 ? this.svPreparedPrefixDecodeMs : 0;
      if (preparedSamples > 0) {
        prefixStream = this.svPreparedPrefixStream;
      } else {
        // 预解码前缀长于切点时整条作废；上面已冻结扩展并等完其上全部任务，当场关掉，
        // 不留到会话结束才被回收（P6 收尾残留原生流）。
        this.svPreparedPrefixStream?.close();
      }
      if (prefixStream === undefined) prefixStream = this.recognizer.createStream();
      const activePrefixStream: OnlineStream = prefixStream;
      this.svPreparedPrefixStream = undefined;
      this.svPreparedPrefixSamples = 0;
      this.svPreparedPrefixDecodeMs = 0;
      this.stream = activePrefixStream;
      if (preparedSamples < split.prefix.length) {
        const prefixWave: Samples = {
          samples: split.processedPrefix.slice(preparedSamples), sampleRate: ASR_SAMPLE_RATE_HZ
        } as Samples;
        activePrefixStream.acceptWaveform(prefixWave);
      }
      if (!this.svSpeakerScorePrepared) {
        cleanPrefixScoreTask = this.computeCleanPrefixSpeakerScoreAsync(split)
          .then((score: number | undefined): void => { cleanPrefixScore = score; })
          .catch((e: Object): void => { cleanPrefixScoreError = e; });
      }
      let decodeDurationMs = 0;
      let decodeError: Object | undefined;
      const decodeTask = this.flushAdaptiveFinalTailAsync(
        activePrefixStream, 'speaker-prefix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS)
        .then(async (tailDecodeMs: number): Promise<number> => {
          activePrefixStream.inputFinished();
          return tailDecodeMs + await this.recognizer.decodeAsync(activePrefixStream);
        })
        .then((durationMs: number): void => { decodeDurationMs = durationMs; })
        .catch((e: Object): void => { decodeError = e; });
      await Promise.all([cleanPrefixScoreTask, decodeTask]);
      if (decodeError !== undefined) throw new Error(`${decodeError}`);
      if (cleanPrefixScoreError !== undefined) throw new Error(`${cleanPrefixScoreError}`);
      if (this.callbackGate.isClosed()) {
        speculativeStream.close();
        return true;
      }
      if (!isCurrent()) {
        prefixStream.close();
        prefixStream = undefined;
        this.stream = speculativeStream;
        this.streamStartSample = speculativeStreamStartSample;
        return false;
      }
      const clean = this.recognizer.getResult(prefixStream);
      if (clean.text.length === 0 && clean.tokens.length === 0) {
        if (!split.prefixIsTarget) {
          Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=arrival-prefix-empty ` +
            `cutSample=${split.cutSample} reason=${finalizer.lastResolutionReason()} lane=async`);
          prefixStream.close();
          prefixStream = undefined;
          await this.commitEmptyArrivalSuffixAsync(
            speculativeStream, speculativeStreamStartSample, split,
            isLast, endpointTriggered, finishTriggered);
          return true;
        }
        // 判空在写入前缀分数之前：回退后整句按推测结果重新打分，不能沿用只属于前缀的分数。
        this.fallBackFromEmptyCleanPrefix(prefixStream, speculativeStream, speculativeStreamStartSample, split);
        prefixStream = undefined;
        return false;
      }
      if (!this.svSpeakerScorePrepared) {
        this.svCleanPrefixSpeakerScore = cleanPrefixScore;
        this.svSpeakerScorePrepared = true;
      }

      this.speakerPcmBuffers.clearAll();
      this.speakerPcmBuffers.observe(
        split.prefix, true, this.targetSpeakerEnabled || this.speakerVadEnabled);
      this.effectiveSpeechBuffer.reset();
      this.effectiveSpeechBuffer.observe(split.prefix);
      this.effectiveSpeechBuffer.confirmSpeech();
      this.pcmBytesAccepted = split.prefix.length * 2;
      if (split.prefixIsTarget) {
        this.svTargetConfirmed = true;
      }
      this.svRejectCurrentUtterance = false;
      speculativeStream.close();
      if (!endpointTriggered) {
        if (!this.emitSpeakerVadEndpoint()) return true;
        if (this.reentryQueue.consumeStopAtEndpoint()) isLast = true;
      }
      const prefixIsLast = isLast && !finishTriggered;
      this.dispatchFinal(true,
        preparedDecodeMs + decodeDurationMs, prefixIsLast,
        speculativeStreamStartSample + split.cutSample, !split.prefixIsTarget);
      if (this.callbackGate.isClosed()) return true;
      if (prefixIsLast) {
        this.notifyStopped();
        return true;
      }

      const suffixStream = this.recognizer.createStream();
      prefixStream.close();
      prefixStream = undefined;
      this.stream = suffixStream;
      this.streamStartSample = speculativeStreamStartSample + split.cutSample;
      this.speculativeTimestampsSnapshot = [];
      this.recognizerResetGeneration += 1;
      this.svAwaitingTargetAfterDeparture = split.prefixIsTarget;
      this.resetVadGateState();
      this.pcmBytesAccepted = split.suffix.length * 2;
      this.firstPcmMs = Date.now();
      if (split.prefixIsTarget) {
        this.svAwaitingTargetAfterDeparture = true;
        this.svRejectCurrentUtterance = true;
      } else {
        this.svAwaitingTargetAfterDeparture = false;
        this.svRejectCurrentUtterance = false;
        this.svPrecededByRejectedUtterance = false;
        this.speakerPcmBuffers.clearAll();
        this.effectiveSpeechBuffer.reset();
      }
      if (finishTriggered) {
        this.replaySpeakerSuffixForFinish(split);
      } else {
        await this.replaySpeakerSuffixAsync(split);
      }
      if (finishTriggered && !this.callbackGate.isClosed()) {
        const suffixTailDecodeMs = await this.flushAdaptiveFinalTailAsync(
          this.stream, 'speaker-suffix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS);
        this.stream.inputFinished();
        await this.drainFinalWithSpeakerScoreAsync(true, suffixTailDecodeMs);
        if (!this.callbackGate.isClosed()) this.notifyStopped();
        return true;
      }
      const splitDebugMessage = `speaker turn clean split: cutSample=${split.cutSample} ` +
        `prefix=${split.prefix.length} suffix=${split.suffix.length}`;
      this.callbackGate.invoke((): void => {
        this.callback.onDebug?.(splitDebugMessage);
      });
      return true;
    } catch (e) {
      if (this.stream !== speculativeStream) speculativeStream.close();
      if (prefixStream !== undefined && this.stream !== prefixStream) prefixStream.close();
      this.streamStartSample = speculativeStreamStartSample;
      if (this.callbackGate.isClosed()) return true;
      this.callbackGate.invoke((): void => {
        this.callback.onError?.(new AsrError(
          AsrErrorCode.DECODE_FAILED, `speaker turn clean re-decode failed: ${e}`));
      });
      this.close();
      return true;
    }
  }

  /**
   * 前缀重解码没有任何 text/token（实测保守前缀只有 0.5 s 且落在无字处）：不切分、不报错，
   * 退回推测结果，由调用方按正常端点/收尾路径走同一套机主门控，非机主段仍会被相似度拒绝。
   * 与安卓 clean-prefix-empty-fallback 相同；此前这里抛 DECODE_FAILED 并关闭整个会话。
   */
  private fallBackFromEmptyCleanPrefix(prefixStream: OnlineStream, speculativeStream: OnlineStream,
    speculativeStreamStartSample: number, split: SpeakerTurnSplit): void {
    prefixStream.close();
    this.stream = speculativeStream;
    this.streamStartSample = speculativeStreamStartSample;
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} decision=clean-prefix-empty-fallback ` +
      `cutSample=${split.cutSample}`);
    const message = `speaker turn clean prefix had no ASR evidence (cutSample=${split.cutSample}); keeping speculative final`;
    this.callbackGate.invoke((): void => {
      this.callback.onDebug?.(message);
    });
  }

  private resolveSpeakerTurnContainment(finalizer: SpeakerTurnFinalizer,
    unresolvedReason: string): SpeakerTurnSplit | undefined {
    if (!this.canContainSpeakerTurn(unresolvedReason)) return undefined;
    const split = finalizer.resolveContainment();
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} resolver=containment ` +
      `decision=${split === undefined ? 'reject' : 'split'} unresolvedReason=${unresolvedReason} ` +
      `reason=${finalizer.lastResolutionReason()}`);
    return split;
  }

  private canContainSpeakerTurn(unresolvedReason: string): boolean {
    if (!isSpeakerTurnSegmentationModelLoaded()) return false;
    // A falling target score alone cannot distinguish sequential speech from overlap, and
    // simultaneous speech has no single cut, so overlap stays outside this contract.
    if (unresolvedReason === 'unsupported-overlap') return false;
    // Diarization found target -> other and merely disagreed on the exact cut with the
    // independent score-transition band.
    if (unresolvedReason.startsWith('sequential-boundary-ambiguous:')) return true;
    // Two consecutive windows below the threshold after a confirmed target are independent proof
    // that the target left -- but only once at least one of them carried VAD speech, which is why
    // hasPendingDeparture() requires it: windows diluted by post-speech silence score low on the
    // target's own audio (缺陷 #98). When neither resolver can place the boundary -- diarization
    // could not prove the pair, or the acoustic candidates failed their left/right verification -- the
    // conservative prefix holds only audio that predates the last target-positive window. That is
    // strictly better than publishing a known mixture, which is what failing open did on device.
    return (this.svTurnFinalizer?.hasPendingDeparture() ?? false) &&
      SPEAKER_TURN_CONTAINABLE_REASONS.some(
        (prefix: string): boolean => unresolvedReason.startsWith(prefix));
  }

  private resolveSpeakerTurnSplit(finalizer: SpeakerTurnFinalizer,
    config: SpeakerVadConfig, finishTriggered: boolean = false,
    atFinish: boolean = false): SpeakerTurnSplit | undefined {
    if (!isSpeakerTurnSegmentationModelLoaded()) {
      if (!this.speakerTurnSegmenterUnavailable) {
        finalizer.deferResolution('diarizer-loading');
        return undefined;
      }
      return this.resolveSpeakerTurnAcoustic(finalizer, config, [], 'unavailable', atFinish);
    }
    const diarizationStartMs = Date.now();
    const segments = processSpeakerTurnSegmentation(finalizer.samples());
    const diarizationMs = Date.now() - diarizationStartMs;
    // Existing target Speaker VAD remains single-speaker-only. Speaker diarization consumes the
    // full speakerMask through its separate path; do not silently reinterpret overlap here.
    const resolvedSegments = segments
      .filter((segment: SpeakerTurnSegmentationSegment): boolean =>
        segment.speakerMask > 0 &&
        (segment.speakerMask & (segment.speakerMask - 1)) === 0)
      .map(
      (segment: SpeakerTurnSegmentationSegment): SpeakerTurnSegment => new SpeakerTurnSegment(
        segment.startSample,
        segment.endSample,
        segment.speaker));
    const scoreCluster = (samples: Float32Array, _speaker: number): number | undefined => {
      if (samples.length === 0) return undefined;
      return this.scoreSamples(samples);
    };
    const diarizedSplit = finishTriggered ?
      finalizer.resolveDiarizedAtFinish(resolvedSegments, config.threshold, scoreCluster, false) :
      finalizer.resolveDiarized(resolvedSegments, config.threshold, scoreCluster, true);
    const diarizationReason = finalizer.lastResolutionReason();
    const audioMs = finalizer.sampleCount() * 1000 / ASR_SAMPLE_RATE_HZ;
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} resolver=diarization ` +
      `segments=${resolvedSegments.length} inferMs=${diarizationMs} ` +
      `rtf=${(diarizationMs / Math.max(1, audioMs)).toFixed(3)} ` +
      `decision=${diarizedSplit === undefined ? 'ambiguous' : 'split'} ` +
      `reason=${diarizationReason}`);
    if (diarizedSplit !== undefined) return diarizedSplit;
    // A finish-time departure used to stop here, publishing the speculative mixture whenever
    // diarization could not prove a target -> other pair. Measured on device: pyannote clustering
    // collapsed both voices into one label (diarization-speaker-count:1) while the streaming
    // scores had already fallen 0.70 -> 0.17, and the next speaker's first sentence was published
    // inside the owner's final. The acoustic resolver verifies its own candidate with independent
    // left/right target scores, so it is reached at finish too.
    // Overlap is explicitly outside this feature's contract. For every other ambiguous or
    // contradictory diarization result, fall back to the independently bounded acoustic/token
    // resolver instead of either trusting a false local-speaker change or abandoning the endpoint.
    if (diarizationReason === 'unsupported-overlap') return undefined;
    const boundaryHints = resolvedSegments.slice(1).map(
      (segment: SpeakerTurnSegment): number => segment.startSample);
    const acousticSplit = this.resolveSpeakerTurnAcoustic(
      finalizer, config, boundaryHints, diarizationReason, atFinish);
    if (acousticSplit !== undefined) return acousticSplit;
    // Preserve the independently confirmed target -> other classification while the acoustic
    // resolver waits for right-side context. Otherwise the timeout/finish path would see only
    // "insufficient context" and incorrectly fall back to publishing the mixed speculative final.
    if (diarizationReason.startsWith('diarization-boundary-after-score-transition:')) {
      const acousticReason = finalizer.lastResolutionReason();
      finalizer.deferResolution(
        `sequential-boundary-ambiguous:${diarizationReason}:${acousticReason}`);
    }
    return undefined;
  }

  private resolveSpeakerTurnAcoustic(finalizer: SpeakerTurnFinalizer,
    config: SpeakerVadConfig, boundaryHints: number[], diarizationReason: string,
    atFinish: boolean = false): SpeakerTurnSplit | undefined {
    const fallbackStartMs = Date.now();
    const speculative = this.recognizer.getResult(this.stream);
    // 边界校验用实测下沿（未确认门限）而不是调用方阈值：非机主窗口可能擦着阈值过线，
    // 用宽松阈值会判不出任何切点，只能退回保守前缀并把机主整句截短。
    const boundaryThreshold = speakerFinalGateScore(config.threshold, false);
    const fallback = finalizer.resolve(speculative.timestamps, boundaryThreshold,
      (samples: Float32Array, _start: number, _end: number): number | undefined => {
        if (samples.length === 0) return undefined;
        return this.scoreSamples(samples);
      }, boundaryHints, atFinish);
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} resolver=acoustic-fallback ` +
      `inferMs=${Date.now() - fallbackStartMs} ` +
      `decision=${fallback === undefined ? 'ambiguous' : 'split'} ` +
      `diarizationReason=${diarizationReason} reason=${finalizer.lastResolutionReason()}`);
    return fallback;
  }

  private replaySpeakerSuffix(split: SpeakerTurnSplit): void {
    let offset = 0;
    while (offset < split.suffix.length && !this.callbackGate.isClosed()) {
      let chunkSize = split.suffix.length - offset;
      const config = this.effectiveSpeakerVad();
      if (config !== undefined) {
        chunkSize = Math.min(chunkSize,
          this.speakerVadScoreScheduler(config).samplesUntilNextScore());
      }
      this.feedChunkAndDecode(
        split.suffix.slice(offset, offset + chunkSize),
        split.processedSuffix.slice(offset, offset + chunkSize), true);
      offset += chunkSize;
    }
  }

  private async replaySpeakerSuffixAsync(split: SpeakerTurnSplit): Promise<void> {
    let offset = 0;
    while (offset < split.suffix.length && !this.callbackGate.isClosed()) {
      let chunkSize = split.suffix.length - offset;
      const config = this.effectiveSpeakerVad();
      if (config !== undefined) {
        chunkSize = Math.min(chunkSize,
          this.speakerVadScoreScheduler(config).samplesUntilNextScore());
      }
      await this.feedChunkAndDecodeAsync(
        split.suffix.slice(offset, offset + chunkSize),
        split.processedSuffix.slice(offset, offset + chunkSize), true);
      offset += chunkSize;
    }
  }

  // A finish-triggered split has already established that the suffix belongs to a non-target
  // speaker. Seed the fresh stream directly so shutdown performs one final ASR decode instead of
  // replaying the real-time Speaker VAD and online decode pipeline first.
  private replaySpeakerSuffixForFinish(split: SpeakerTurnSplit): void {
    if (this.callbackGate.isClosed()) return;
    this.effectiveSpeechBuffer.observe(split.suffix);
    this.speakerPcmBuffers.observe(
      split.suffix, true, this.targetSpeakerEnabled || this.speakerVadEnabled);
    const wave: Samples = {
      samples: split.processedSuffix,
      sampleRate: ASR_SAMPLE_RATE_HZ
    } as Samples;
    this.stream.acceptWaveform(wave);
  }

  private speakerScoringWindowSamples(): number {
    const sv = this.effectiveSpeakerVad();
    const winSec = sv !== undefined ? sv.winSec : 1.5;
    return Math.max(1, Math.round(winSec * ASR_SAMPLE_RATE_HZ));
  }

  private speakerScoringHopSamples(): number {
    const sv = this.effectiveSpeakerVad();
    const hopSec = sv !== undefined ? sv.hopSec : 0.5;
    return Math.max(1, Math.round(hopSec * ASR_SAMPLE_RATE_HZ));
  }

  private scoreSamples(samples: Float32Array, forFinal: boolean = false): number | undefined {
    if (this.targetExtractor === undefined || this.targetSpeaker === undefined || samples.length === 0) {
      return undefined;
    }
    const winSamples = this.speakerScoringWindowSamples();
    if (!forFinal || samples.length <= winSamples) {
      let embedding = this.speakerWindowMemo.lookup(samples, 0, samples.length);
      if (embedding === undefined) {
        const stream = this.targetExtractor.createStream();
        try {
          const wave: Samples = { samples: samples, sampleRate: 16000 } as Samples;
          stream.acceptWaveform(wave);
          if (!this.targetExtractor.isReady(stream)) return undefined;
          embedding = this.targetExtractor.compute(stream);
          this.speakerWindowMemo.put(samples, embedding, 0, samples.length);
        } finally {
          stream.close();
        }
      }
      const score = this.targetSimilarity(embedding, undefined, forFinal);
      if (!forFinal) this.lastSpeakerVadScore = score;
      return score;
    }
    const hopSamples = this.speakerScoringHopSamples();
    const starts = speakerSlidingWindowStarts(samples.length, winSamples, hopSamples);
    let best = Number.NEGATIVE_INFINITY;
    let found = false;
    for (let idx = 0; idx < starts.length; idx++) {
      const start = starts[idx];
      let embedding = this.speakerWindowMemo.lookup(samples, start, winSamples);
      if (embedding === undefined) {
        const slice = samples.slice(start, start + winSamples);
        const stream = this.targetExtractor.createStream();
        try {
          const wave: Samples = { samples: slice, sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
          stream.acceptWaveform(wave);
          if (!this.targetExtractor.isReady(stream)) return undefined;
          embedding = this.targetExtractor.compute(stream);
          this.speakerWindowMemo.put(samples, embedding, start, winSamples);
        } finally {
          stream.close();
        }
      }
      const score = this.targetSimilarity(embedding, undefined, true);
      if (score > best) best = score;
      found = true;
    }
    return found ? best : undefined;
  }

  private async scoreSamplesAsync(samples: Float32Array,
    forFinal: boolean = false): Promise<number | undefined> {
    const extractor = this.targetExtractor;
    const targetSpeaker = this.targetSpeaker;
    if (extractor === undefined || targetSpeaker === undefined || samples.length === 0) {
      return undefined;
    }
    const winSamples = this.speakerScoringWindowSamples();
    if (!forFinal || samples.length <= winSamples) {
      const cached = this.speakerWindowMemo.lookup(samples, 0, samples.length);
      if (cached !== undefined) return this.targetSimilarity(cached, targetSpeaker, forFinal);
      const stream = extractor.createStream();
      try {
        const wave: Samples = { samples: samples, sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
        stream.acceptWaveform(wave);
        if (!extractor.isReady(stream)) return undefined;
        const embedding = await extractor.computeAsync(stream);
        this.speakerWindowMemo.put(samples, embedding, 0, samples.length);
        return this.targetSimilarity(embedding, targetSpeaker, forFinal);
      } finally {
        stream.close();
      }
    }
    const hopSamples = this.speakerScoringHopSamples();
    const starts = speakerSlidingWindowStarts(samples.length, winSamples, hopSamples);
    const embeddings: (Float32Array | undefined)[] = [];
    const missIndices: number[] = [];
    const missStarts: number[] = [];
    const missStreams: OnlineStream[] = [];
    try {
      for (let idx = 0; idx < starts.length; idx++) {
        const start = starts[idx];
        const cached = this.speakerWindowMemo.lookup(samples, start, winSamples);
        embeddings.push(cached);
        if (cached !== undefined) continue;
        const stream = extractor.createStream();
        const slice = samples.slice(start, start + winSamples);
        const wave: Samples = { samples: slice, sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
        stream.acceptWaveform(wave);
        if (extractor.isReady(stream)) {
          missStreams.push(stream);
          missIndices.push(idx);
          missStarts.push(start);
        } else {
          stream.close();
        }
      }
      const computed = missStreams.length > 0 ?
        await extractor.computeBatchAsync(missStreams) : [];
      for (let missIdx = 0; missIdx < missIndices.length; missIdx++) {
        const windowIdx = missIndices[missIdx];
        const embedding = missIdx < computed.length ? computed[missIdx] : undefined;
        if (embedding !== undefined) {
          this.speakerWindowMemo.put(samples, embedding, missStarts[missIdx], winSamples);
          embeddings[windowIdx] = embedding;
        }
      }
    } finally {
      for (let idx = 0; idx < missStreams.length; idx++) missStreams[idx].close();
    }
    let best = Number.NEGATIVE_INFINITY;
    let found = false;
    for (let idx = 0; idx < embeddings.length; idx++) {
      const embedding = embeddings[idx];
      if (embedding !== undefined) {
        const score = this.targetSimilarity(embedding, targetSpeaker, true);
        if (score > best) best = score;
        found = true;
      }
    }
    return found ? best : undefined;
  }

  private async scoreSamplesBatchAsync(
    requests: Float32Array[]): Promise<(number | undefined)[]> {
    const extractor = this.targetExtractor;
    const targetSpeaker = this.targetSpeaker;
    const scores: (number | undefined)[] = [];
    if (extractor === undefined || targetSpeaker === undefined || requests.length === 0) {
      for (let index = 0; index < requests.length; index++) scores.push(undefined);
      return scores;
    }
    const cachedEmbeddings: (Float32Array | undefined)[] = [];
    const missIndices: number[] = [];
    const streams: OnlineStream[] = [];
    try {
      for (let index = 0; index < requests.length; index++) {
        const samples = requests[index];
        if (samples.length === 0) {
          for (let fill = 0; fill < requests.length; fill++) scores.push(undefined);
          return scores;
        }
        const cached = this.speakerWindowMemo.lookup(samples, 0, samples.length);
        cachedEmbeddings.push(cached);
        if (cached !== undefined) continue;
        const stream = extractor.createStream();
        streams.push(stream);
        missIndices.push(index);
        const wave: Samples = { samples, sampleRate: ASR_SAMPLE_RATE_HZ } as Samples;
        stream.acceptWaveform(wave);
        if (!extractor.isReady(stream)) {
          for (let fill = 0; fill < requests.length; fill++) scores.push(undefined);
          return scores;
        }
      }
      const computedEmbeddings = streams.length > 0 ?
        await extractor.computeBatchAsync(streams) : [];
      for (let missIdx = 0; missIdx < missIndices.length; missIdx++) {
        const reqIdx = missIndices[missIdx];
        const embedding = missIdx < computedEmbeddings.length ? computedEmbeddings[missIdx] : undefined;
        if (embedding !== undefined) {
          this.speakerWindowMemo.put(requests[reqIdx], embedding, 0, requests[reqIdx].length);
          cachedEmbeddings[reqIdx] = embedding;
        }
      }
      for (let index = 0; index < requests.length; index++) {
        const embedding = cachedEmbeddings[index];
        scores.push(embedding === undefined ? undefined :
          this.targetSimilarity(embedding, targetSpeaker));
      }
      return scores;
    } finally {
      for (let index = 0; index < streams.length; index++) streams[index].close();
    }
  }

  private async resolveWithAsyncSpeakerScores(
    resolver: (score: (samples: Float32Array) => number | undefined) => SpeakerTurnSplit | undefined,
    isCurrent: () => boolean = (): boolean => true,
    beforeScores?: () => void
  ): Promise<SpeakerTurnSplit | undefined> {
    const scores: (number | undefined)[] = [];
    for (let pass = 0; pass < 8; pass++) {
      if (!isCurrent()) return undefined;
      let cursor = 0;
      const requests: Float32Array[] = [];
      const split = resolver((samples: Float32Array): number | undefined => {
        const index = cursor++;
        if (index < scores.length) return scores[index];
        requests.push(samples.slice());
        return undefined;
      });
      if (requests.length === 0) return split;
      beforeScores?.();
      const resolvedScores = await this.scoreSamplesBatchAsync(requests);
      if (!isCurrent()) return undefined;
      for (let index = 0; index < resolvedScores.length; index++) {
        scores.push(resolvedScores[index]);
      }
    }
    return undefined;
  }

  private async resolveSpeakerTurnSplitAsync(finalizer: SpeakerTurnFinalizer,
    config: SpeakerVadConfig, finishTriggered: boolean = false,
    isCurrent: () => boolean = (): boolean => true,
    atFinish: boolean = false): Promise<SpeakerTurnSplit | undefined> {
    if (!isSpeakerTurnSegmentationModelLoaded()) {
      if (!this.speakerTurnSegmenterUnavailable) {
        finalizer.deferResolution('diarizer-loading');
        return undefined;
      }
      return this.resolveSpeakerTurnAcousticAsync(
        finalizer, config, [], 'unavailable', isCurrent, atFinish);
    }
    const diarizationStartMs = Date.now();
    const segments = await processSpeakerTurnSegmentationAsync(finalizer.samples());
    if (!isCurrent()) return undefined;
    const diarizationMs = Date.now() - diarizationStartMs;
    const resolvedSegments = segments
      .filter((segment: SpeakerTurnSegmentationSegment): boolean =>
        segment.speakerMask > 0 &&
        (segment.speakerMask & (segment.speakerMask - 1)) === 0)
      .map(
      (segment: SpeakerTurnSegmentationSegment): SpeakerTurnSegment => new SpeakerTurnSegment(
        segment.startSample, segment.endSample, segment.speaker));
    const diarizedSplit = await this.resolveWithAsyncSpeakerScores(
      (score: (samples: Float32Array) => number | undefined): SpeakerTurnSplit | undefined => {
        const cluster = (samples: Float32Array, _speaker: number): number | undefined =>
          score(samples);
        return finishTriggered ?
          finalizer.resolveDiarizedAtFinish(resolvedSegments, config.threshold, cluster, false) :
          finalizer.resolveDiarized(resolvedSegments, config.threshold, cluster, true);
      }, isCurrent);
    if (!isCurrent()) return undefined;
    const diarizationReason = finalizer.lastResolutionReason();
    const audioMs = finalizer.sampleCount() * 1000 / ASR_SAMPLE_RATE_HZ;
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} resolver=diarization-async ` +
      `segments=${resolvedSegments.length} inferMs=${diarizationMs} ` +
      `rtf=${(diarizationMs / Math.max(1, audioMs)).toFixed(3)} ` +
      `decision=${diarizedSplit === undefined ? 'ambiguous' : 'split'} ` +
      `reason=${diarizationReason}`);
    // See resolveSpeakerTurnSplit: a finish-time departure also reaches the acoustic resolver,
    // which verifies its candidate independently of diarization's clustering.
    if (diarizedSplit !== undefined ||
      diarizationReason === 'unsupported-overlap') return diarizedSplit;
    const boundaryHints = resolvedSegments.slice(1).map(
      (segment: SpeakerTurnSegment): number => segment.startSample);
    const acousticSplit = await this.resolveSpeakerTurnAcousticAsync(
      finalizer, config, boundaryHints, diarizationReason, isCurrent, atFinish);
    if (!isCurrent()) return undefined;
    if (acousticSplit !== undefined) return acousticSplit;
    if (diarizationReason.startsWith('diarization-boundary-after-score-transition:')) {
      const acousticReason = finalizer.lastResolutionReason();
      finalizer.deferResolution(
        `sequential-boundary-ambiguous:${diarizationReason}:${acousticReason}`);
    }
    return undefined;
  }

  private async resolveSpeakerTurnAcousticAsync(finalizer: SpeakerTurnFinalizer,
    config: SpeakerVadConfig, boundaryHints: number[],
    diarizationReason: string,
    isCurrent: () => boolean = (): boolean => true,
    atFinish: boolean = false): Promise<SpeakerTurnSplit | undefined> {
    const fallbackStartMs = Date.now();
    const speculativeTimestamps = this.speculativeTimestampsSnapshot.slice();
    const fallback = await this.resolveWithAsyncSpeakerScores(
      (score: (samples: Float32Array) => number | undefined): SpeakerTurnSplit | undefined =>
        finalizer.resolve(speculativeTimestamps, config.threshold,
          (samples: Float32Array, _start: number, _end: number): number | undefined =>
          score(samples), boundaryHints, atFinish), isCurrent,
      (): void => { this.extendSpeakerTurnPrefixPreparationAsync(finalizer); });
    if (!isCurrent()) return undefined;
    Logger.metric(`kind=SPEAKER_TURN sessionId=${this.sessionId} resolver=acoustic-fallback-async ` +
      `inferMs=${Date.now() - fallbackStartMs} ` +
      `decision=${fallback === undefined ? 'ambiguous' : 'split'} ` +
      `diarizationReason=${diarizationReason} reason=${finalizer.lastResolutionReason()}`);
    return fallback;
  }

  private rememberSpeculativeTimestamps(timestamps: number[]): void {
    this.speculativeTimestampsSnapshot = timestamps.slice();
  }

  private toSessionGlobalTimestamps(timestamps: number[]): number[] {
    const offsetSec = this.streamStartSample / ASR_SAMPLE_RATE_HZ;
    return timestamps.map((timestamp: number): number => timestamp + offsetSec);
  }

  private dispatchSessionMetrics(): void {
    const metrics = new AmphionMetrics();
    metrics.kind = AmphionMetricsKind.SESSION;
    metrics.language = this.language;
    metrics.sessionId = this.sessionId;
    metrics.totalUtterances = this.utteranceIndex;
    metrics.totalPcmBytes = this.totalPcmBytes;
    metrics.avgRtf = average(this.rtfValues);
    metrics.p95Rtf = p95(this.rtfValues);
    this.callback.onMetrics?.(metrics);
    Logger.metric(metrics.toLogLine());
  }

  private isInputTerminated(): boolean {
    // An endpoint may consume stop while the adapter still awaits diarization or a
    // deferred speaker score. Callback lifetime must not reopen native audio input.
    return this.callbackGate.isClosed() || this.stoppedNotified || this.stopNotificationPending;
  }

  /** 复核预览仍属于当前句、会话未收尾且正式 stream 尚未出字，才作为 partial 发布。 */
  private publishPreview(token: number, text: string): void {
    const preview = this.partialPreview;
    if (preview === undefined || this.isInputTerminated() || !preview.isCurrent(token) ||
      this.lastPartialText.length > 0) return;
    preview.finishForSession();
    Logger.metric(`kind=PREVIEW action=publish sessionId=${this.sessionId} chars=${text.length}`);
    const result = new AsrResult();
    result.text = text;
    if (this.firstPartialLatencyMs < 0 && this.firstPcmMs >= 0) {
      this.firstPartialLatencyMs = Date.now() - this.firstPcmMs;
    }
    if (!this.callbackGate.invoke((): void => { this.callback.onPartial?.(result.text); })) return;
    this.callbackGate.invoke((): void => { this.callback.onPartialResult?.(result); });
  }

  private onPreviewSettled(): void {
    if (this.stopNotificationPending && !this.callbackGate.isClosed() &&
      this.pendingSpeakerFinals.length === 0) {
      this.stopNotificationPending = false;
      this.notifyStopped();
    }
    this.releaseStreamIfClosed();
  }

  private notifyStopped(): void {
    if (this.stoppedNotified) return;
    // 预览解码仍在用 recognizer 上的一条临时 stream：落定后再通知停止，complete 时 liveStreams 才归零。
    if (this.pendingSpeakerFinals.length > 0 || (this.partialPreview?.pending() ?? 0) > 0) {
      this.stopNotificationPending = true;
      return;
    }
    this.stoppedNotified = true;
    this.callback.onSessionStopped?.();
  }

  private releaseStreamIfClosed(): void {
    if (!this.callbackGate.isClosed() || this.streamCallDepth > 0 ||
      this.speakerInferenceLane.pending() > 0 || this.svPrefixPreparationPending > 0 ||
      (this.partialPreview?.pending() ?? 0) > 0 ||
      this.svSpeculativeScorePending > 0 || this.streamReleased) return;
    if (!this.runtimeLease.releaseAfterClose((): void => {
      this.stream.close();
      this.streamReleased = true;
      this.onStreamReleased();
    })) {
      Logger.w(`session ${this.sessionId} stream close failed; Runtime lease retained`);
    }
  }
}

/**
 * 音频写入路径的异常原先只以 `${e}` 上报，文本形如 "Error: Invalid parameter"，
 * 既没有 NAPI 侧 code 也没有调用栈，无法定位到具体哪一个原生调用。
 * 这里把三者都打到设备日志；上报给调用方的错误保持不变。
 */
function logAcceptFailure(site: string, error: Object): void {
  const business = error as BusinessError;
  const code = business?.code;
  const stack = business?.stack;
  hilog.error(0x0000, 'AmphionAsrAccept',
    '%{public}s threw: text=%{public}s napiCode=%{public}s',
    site, `${error}`, code === undefined ? 'none' : `${code}`);
  if (stack !== undefined) {
    hilog.error(0x0000, 'AmphionAsrAccept', '%{public}s stack: %{public}s', site, `${stack}`);
  }
}
