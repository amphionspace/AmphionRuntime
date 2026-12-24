import { DualFilmRecognitionSession } from './DualFilmRecognitionSession';
import { ParallelTargetRecognitionSession, ParallelTargetOptions } from './ParallelTargetRecognitionSession';
import { DiarizationCommitClock } from './diarization/DiarizationCommitClock';
import { SpeakerDiarizationTranscriptState } from './diarization/SpeakerDiarizationTranscriptState';
import { ResultAudioTimeline, resolveDiarizationQos } from 'amphion_asr';
import { AmphionDeviceIdProvider, AmphionLicenseStatus, AmphionLogLevel, AmphionRuntime, AmphionOptions, AsrCallback, AsrConfig, AsrEngine, AsrError, AsrErrorCode, AsrLanguage, AsrResult, AsrSession, SpeakerEnroller } from 'amphion_asr';
import { PoliceEnhancePipeline, PoliceAssets } from 'amphion_police';
import { PoliceEnhanceResult, PoliceTextSpan as PoliceEnhanceSpan } from 'amphion_police';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import deviceInfo from '@ohos.deviceInfo';
import hilog from '@ohos.hilog';
import { validateAudioInfo } from './AudioInfoValidation';
import { strictBooleanParam } from './BooleanParam';
import { DingqiaoSpeakerModelAssets } from './DingqiaoSpeakerModelAssets';
import { V95ModelAssets } from './V95ModelAssets';
import { V95SpeakerVerifier } from './V95SpeakerVerifier';
import { V95StreamingSession, V95StreamingSessionOptions } from 'amphion_asr';
import { RecognitionSessionBackend, SwitchableRecognitionSession } from './SwitchableRecognitionSession';
import { CoreRecognitionSessionBackend } from './CoreRecognitionSessionBackend';
import { DiagnosticsModule } from './DiagnosticsModule';
import { FinishShutdownGate } from './FinishShutdownGate';
import {
  endpointRecognizerConfigKey,
  endpointRecognizerRuntimeConfigKey,
  longFormMaxUtteranceSec,
  rule3Policy
} from './EndpointRulePolicy';
import { rejectedFinalCompletesSession } from './RejectedFinalLifecycle';
import { SessionAudioDispatcher } from './SessionAudioDispatcher';
import { maxAudioBytesOf } from './SessionAudioLimit';
import { SessionStartGate } from './SessionStartGate';
import { targetSpeakerEnhancementConfig } from './TargetSpeakerEnhancementConfig';
import { TargetSpeakerEnhancer } from './TargetSpeakerEnhancer';
import {
  TargetSpeakerEnhancementObserver,
  TargetSpeakerEnhancementPipeline
} from './TargetSpeakerEnhancementStream';
import { PoliceFinalSession } from './PoliceEnhancementPolicy';
import { PoliceFinalText, PoliceTextProvenance, PoliceTextSpan } from './PoliceEnhancementPolicy';
import { hasVoiceprintCapability } from './VoiceprintCapability';
import { VoiceprintStore } from './VoiceprintStore';
import {
  AudioInfo,
  CreateEngineCallback,
  CreateEngineParams,
  DiagnosticExportCallback,
  DiagnosticOptions,
  DINGQIAO_VOICEPRINT_MAX_SEC,
  DINGQIAO_VOICEPRINT_MIN_SAMPLES,
  DINGQIAO_VOICEPRINT_MIN_SEC,
  DingqiaoErrorCode,
  DingqiaoEventCode,
  DiarizedUtterance,
  LicenseActivationCallback,
  LicenseActivationResult,
  LicenseInfo,
  PrepareRuntimeCallback,
  RecognitionListener,
  SpeakerDiarizationDegradedReason,
  SpeakerDiarizationResult,
  SpeakerDiarizationUpdate,
  SpeechRecognitionEngine,
  SpeechRecognitionResult,
  StartParams,
  VoiceprintRegisterParams,
  VoiceprintRegisterResult
} from './DingqiaoModels';
import { validateSpeakerDiarizationConfig, validateSpeakerIdentityMode } from './diarization/SpeakerDiarizationConfigPolicy';
import { SpeakerEmbedFn } from './diarization/SpeakerIdentityResolver';
import { SortformerLocalClientOptions } from './diarization/SortformerLocalClient';
import { SpeakerDiarizationFinishBarrier, SpeakerDiarizationFinishOutput } from
  './diarization/SpeakerDiarizationFinishBarrier';
import { SpeakerDiarizationRuntimeLeaseRegistry } from
  './diarization/SpeakerDiarizationRuntimeLease';
import {
  SpeakerDiarizationFinishProgress,
  SpeakerDiarizationSession,
  SpeakerDiarizationSessionController,
  SpeakerDiarizationSessionObserver
} from './diarization/SpeakerDiarizationSession';
import { LatestRequestGate } from './LatestRequestGate';
import {
  buildAsrConfig,
  buildSessionConfig,
  isSupportedAudioFrameBytes,
  isValidSessionId,
  languageOf,
  numberParam,
  parseLexicon,
  pcm16ToFloat,
  snapshotCreateEngineParams,
  stringArrayParam,
  vadBeginMs,
  vadEndMs,
  validateRecognitionMode
} from './RecognitionConfig';
import { RuntimePreparationSnapshot, RuntimePreparationState } from './RuntimePreparationState';

class SpeakerDiarizationSessionCallback implements SpeakerDiarizationSessionObserver {
  private readonly updateCallback: (update: SpeakerDiarizationUpdate) => void;
  private readonly finishedCallback: (result: SpeakerDiarizationResult) => void;

  constructor(updateCallback: (update: SpeakerDiarizationUpdate) => void,
    finishedCallback: (result: SpeakerDiarizationResult) => void) {
    this.updateCallback = updateCallback;
    this.finishedCallback = finishedCallback;
  }

  onSpeakerDiarizationUpdate(update: SpeakerDiarizationUpdate): void { this.updateCallback(update); }

  onWindowResult(result: SpeakerDiarizationResult): void { this.finishedCallback(result); }

  onFinished(result: SpeakerDiarizationResult): void { this.finishedCallback(result); }
}

/** Keeps the public callback contract intact when the isolated diarization path cannot start. */
class DegradedSpeakerDiarizationSession implements SpeakerDiarizationSessionController {
  private readonly observer: SpeakerDiarizationSessionObserver;
  private readonly transcript: SpeakerDiarizationTranscriptState = new SpeakerDiarizationTranscriptState();
  private readonly clock: DiarizationCommitClock = new DiarizationCommitClock();
  private readonly reason: SpeakerDiarizationDegradedReason;
  private readonly message: string;
  private finished: boolean = false;
  private finishRequested: boolean = false;
  private asrTailObserved: boolean = false;
  private totalSamples: number = 0;
  private lastEndTime: number = 0;
  private windowIndex: number = 0;

  constructor(observer: SpeakerDiarizationSessionObserver,
    reason: SpeakerDiarizationDegradedReason, message: string) {
    this.observer = observer; this.reason = reason; this.message = message;
  }

  append(audio: ArrayBuffer): void {
    if (!this.finished && !this.finishRequested) this.totalSamples += audio.byteLength / 2;
  }

  finishProgress(): SpeakerDiarizationFinishProgress {
    // Nothing was ever inferred here, so there is no backlog and no clustering.
    return {
      stopToDrainedMs: 0, backlogWindowsAtStop: 0, pendingCommitsAtStop: 0,
      inferredWindows: 0, lastCommitClusterMs: -1, inferenceEndMs: 0,
      audioEndMs: Math.round(this.totalSamples / 16), encoderBackend: 'none',
    };
  }

  observeAsrFinal(payload: SpeechRecognitionResult, result: AsrResult): void {
    if (this.finished) return;
    const endTime = (ResultAudioTimeline.endSample(result) ?? this.totalSamples) / 16;
    if (payload.result.length > 0) {
      payload.utteranceId = this.transcript.addUtterance({ rawText: result.rawText,
        text: payload.result, tokens: [], tokenTimesMs: [],
        beginTime: payload.beginTime ?? this.lastEndTime,
        endTime: payload.endTime ?? endTime, audioEndTime: endTime });
    }
    this.lastEndTime = endTime;
    if (payload.isLast) this.asrTailObserved = true;
    this.finishIfReady();
  }

  asrFinalDelivered(result: AsrResult): void {
    if (this.finished || result.isLast) return;
    const sample = ResultAudioTimeline.endSample(result);
    if (sample === undefined) return;
    this.clock.observeEndpoint(sample / 16);
  }

  asrAudioProcessed(endSample: number): void {
    if (this.finished) return;
    this.clock.observeProcessedAudio(endSample / 16);
    let boundary = this.clock.takeReady(Number.POSITIVE_INFINITY);
    while (boundary !== undefined && !this.finished) {
      const output = this.buildResult(boundary.beginTime, boundary.endTime);
      this.transcript.commitThrough(boundary.endTime);
      if (output.utterances.length > 0) {
        this.windowIndex += 1;
        this.observer.onWindowResult(output);
      }
      boundary = this.clock.takeReady(Number.POSITIVE_INFINITY);
    }
  }

  finish(): void { this.finishRequested = true; this.finishIfReady(); }
  decoratePayload(_payload: SpeechRecognitionResult): void {}
  salvage(): void {}
  cleanup(): void { this.finished = true; }

  bestResult(reason?: SpeakerDiarizationDegradedReason, message?: string): SpeakerDiarizationResult {
    const result = this.buildResult(this.clock.beginTime(), this.totalSamples / 16);
    result.degradedReason = reason ?? this.reason;
    result.degradedMessage = message ?? this.message;
    return result;
  }

  private buildResult(beginTime: number, endTime: number): SpeakerDiarizationResult {
    const result = new SpeakerDiarizationResult();
    result.windowIndex = this.windowIndex;
    result.windowBeginTime = Math.round(beginTime); result.windowEndTime = Math.round(endTime);
    result.degraded = true; result.degradedReason = this.reason; result.degradedMessage = this.message;
    result.utterances = this.transcript.finalUtterances(endTime).map(value => {
      const utterance = new DiarizedUtterance();
      utterance.utteranceId = value.utteranceId; utterance.sourceUtteranceId = value.sourceUtteranceId;
      utterance.sourceUtteranceIds = [value.sourceUtteranceId];
      utterance.rawText = value.rawText; utterance.text = value.text;
      utterance.beginTime = value.beginTime; utterance.endTime = value.endTime;
      return utterance;
    });
    return result;
  }

  private finishIfReady(): void {
    if (this.finished || !this.finishRequested || !this.asrTailObserved) return;
    this.finished = true;
    const result = this.bestResult(); result.isSessionFinal = true;
    this.observer.onFinished(result);
  }
}

function policeFinalTextOf(result: PoliceEnhanceResult): PoliceFinalText {
  const provenance = result.provenance;
  if (provenance === undefined) return { text: result.text };
  return {
    text: result.text,
    provenance: {
      sourceText: provenance.sourceText,
      spans: provenance.spans.map((span: PoliceEnhanceSpan): PoliceTextSpan => ({
        sourceBegin: span.sourceBegin, sourceEnd: span.sourceEnd,
        textBegin: span.textBegin, textEnd: span.textEnd,
      })),
    },
  };
}

function fileDurationMs(path: string): number {
  const fp = fs.openSync(path);
  try {
    const size = fs.statSync(fp.fd).size;
    const audioBytes = Math.max(size - (path.toLowerCase().endsWith('.wav') ? 44 : 0), 0);
    return audioBytes * 1000 / 32000;
  } finally {
    fs.close(fp.fd);
  }
}

function baseName(path: string): string {
  const idx = path.lastIndexOf('/');
  return idx >= 0 ? path.substring(idx + 1) : path;
}

class DingqiaoSdkError extends Error {
  errorCode: number;

  constructor(errorCode: number, message: string) {
    super(message);
    this.errorCode = errorCode;
  }
}

function readTextFile(path: string): string {
  const fp = fs.openSync(path);
  try {
    const size = fs.statSync(fp.fd).size;
    const raw = new ArrayBuffer(size);
    fs.readSync(fp.fd, raw);
    return utf8BytesToString(new Uint8Array(raw));
  } finally {
    fs.close(fp.fd);
  }
}

function utf8BytesToString(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length;) {
    const b0 = bytes[i++];
    if (b0 < 0x80) {
      out += String.fromCharCode(b0);
    } else if (b0 < 0xE0 && i < bytes.length) {
      const b1 = bytes[i++] & 0x3F;
      out += String.fromCharCode(((b0 & 0x1F) << 6) | b1);
    } else if (b0 < 0xF0 && i + 1 < bytes.length) {
      const b1 = bytes[i++] & 0x3F;
      const b2 = bytes[i++] & 0x3F;
      out += String.fromCharCode(((b0 & 0x0F) << 12) | (b1 << 6) | b2);
    } else if (i + 2 < bytes.length) {
      const b1 = bytes[i++] & 0x3F;
      const b2 = bytes[i++] & 0x3F;
      const b3 = bytes[i++] & 0x3F;
      const cp = ((b0 & 0x07) << 18) | (b1 << 12) | (b2 << 6) | b3;
      const u = cp - 0x10000;
      out += String.fromCharCode(0xD800 + (u >> 10), 0xDC00 + (u & 0x3FF));
    }
  }
  return out;
}

function extractAsrErrorCode(message: string): number {
  const prefix = 'code=';
  const idx = message.indexOf(prefix);
  if (idx < 0) return -1;
  let end = idx + prefix.length;
  while (end < message.length && message.charCodeAt(end) >= 48 && message.charCodeAt(end) <= 57) end++;
  const parsed = Number(message.substring(idx + prefix.length, end));
  return Number.isFinite(parsed) ? parsed : -1;
}

function mapLicenseErrorCode(asrCode: number): number {
  if (asrCode === AsrErrorCode.LICENSE_MISSING) return DingqiaoErrorCode.LICENSE_FILE_UNREADABLE;
  if (asrCode === AsrErrorCode.LICENSE_EXPIRED || asrCode === AsrErrorCode.LICENSE_MAINTENANCE_EXPIRED) return DingqiaoErrorCode.LICENSE_EXPIRED;
  if (asrCode === AsrErrorCode.LICENSE_APP_MISMATCH ||
    asrCode === AsrErrorCode.LICENSE_CERT_MISMATCH ||
    asrCode === AsrErrorCode.LICENSE_DEVICE_MISMATCH) {
    return DingqiaoErrorCode.LICENSE_DEVICE_MISMATCH;
  }
  if (asrCode === AsrErrorCode.LICENSE_MALFORMED ||
    asrCode === AsrErrorCode.LICENSE_SIGNATURE_INVALID ||
    asrCode === AsrErrorCode.LICENSE_SDK_MAJOR_MISMATCH ||
    asrCode === AsrErrorCode.LICENSE_FEATURE_MISSING) {
    return DingqiaoErrorCode.LICENSE_INVALID;
  }
  return DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED;
}

const STOP_FALLBACK_DELAY_MS: number = 1500;
// Deadline for the whole role finish, measured from stop. A caller measures the
// interval it can see - stop the recording, wait for roles - so the budget is
// anchored there and the salvage reserve is carved out of it rather than added
// to it. ASR is exempt: it must drain every accepted frame, because dropping
// that would drop recognized text, so the real bound is max(ASR drain, this).
// Exceeding the deadline returns what has been clustered so far, marked
// FINISH_TIMEOUT, whose coverage stops at the salvaged point.
// Measured on the NPU encoder the clustering pass is linear and cheap (1.67 ms
// per window: 1.1 s over 479 windows, ~1.5 s extrapolated to 24 minutes), so a
// 24-minute recording that reported 21.6 s was not paying that cost. It was
// paying ASR drain plus a budget that used to start only at the ASR tail, which
// is why that total could exceed the deadline a caller was measuring.
// kind=DIARIZATION_FINISH reports the split, so the next slow finish names its
// own dominant term instead of being inferred.
//
// Below the 15 s a caller measures, not equal to it. What a caller sees is stop
// to onComplete, and expiring costs more than the timer: the barrier completes,
// the engine builds the degraded result, and onResult, onSpeakerDiarizationResult
// and onComplete each dispatch. Measured at 99 ms on a 24-minute session whose
// salvage had already run (deadline 15000 produced finishToCompleteMs 15099, over
// the limit). One second of headroom is about ten times that, and it leaves
// 11 s of clustering before the reserve.
const SPEAKER_DIARIZATION_FINISH_DEADLINE_MS: number = 14000;
// Reserved inside the deadline, not added to it: one in-flight window plus one
// clustering pass on already-inferred evidence.
const SPEAKER_DIARIZATION_SALVAGE_RESERVE_MS: number = 3000;
// Module scope rather than a private static: both the public SDK entry point and
// the engine that emits metrics live in this file and need the same value, and
// exposing it on the exported class would widen the public surface to say it.
let runtimeLogLevel: AmphionLogLevel = AmphionLogLevel.WARN;

class DingqiaoRecognitionEngineImpl implements SpeechRecognitionEngine {
  private context: Context;
  private params: CreateEngineParams;
  private listener?: RecognitionListener;
  private asrEngine: AsrEngine;
  private enhancePipeline?: PoliceEnhancePipeline;
  // 后处理资产是否随包发行。「四川话 / 无警务后处理」包只带解码期热词表，
  // 这里为 false：流水线不构造，调用方传 enablePoliceEnhancement=true 也不生效。
  private readonly policePostprocessingAvailable: boolean;
  private session?: RecognitionSessionBackend;
  private originalSession?: AsrSession;
  private switchableSession?: SwitchableRecognitionSession;
  private audioDispatcher?: SessionAudioDispatcher;
  private busy: boolean = false;
  private destroyed: boolean = false;
  private currentSessionId: string = '';
  private lastFinishedSessionId: string = '';
  private lastAutoFinishedSessionId: string = '';
  private finishRequested: boolean = false;
  private partialEnabled: boolean = true;
  private partialRequested: boolean = true;
  private policeFinalSession?: PoliceFinalSession;
  private finalResultSent: boolean = false;
  private completeSent: boolean = false;
  private maxAudioBytes: number = 0;
  private audioBytesWritten: number = 0;
  private audioFramesWritten: number = 0;
  private voiceprintIds: string[] = [];
  private voiceprintTemplates: Float32Array[] = [];
  private speechActive: boolean = false;
  private startingSession: boolean = false;
  private sessionStartGate: SessionStartGate = new SessionStartGate();
  private cancelRequestedDuringStart: boolean = false;
  private targetSpeakerEnhancer?: TargetSpeakerEnhancer;
  private targetSpeakerEnhancementPipeline?: TargetSpeakerEnhancementPipeline;
  private targetSpeakerEnhancementEnabled: boolean = false;
  private finishShutdownGate: FinishShutdownGate;
  private speakerDiarizationSession?: SpeakerDiarizationSessionController;
  private speakerDiarizationFinishBarrier?: SpeakerDiarizationFinishBarrier<
    SpeechRecognitionResult, SpeakerDiarizationResult>;
  // 当前 asrEngine 是用什么会话级配置建的;下次 startListening 若配置相同则复用,不重载模型。
  private engineCfgKey: string = '';
  private engineRecognizerCfgKey: string = '';
  private readonly diagnosticEngineId: string;

  constructor(context: Context, params: CreateEngineParams, preloadedEngine?: AsrEngine) {
    this.context = context;
    this.params = snapshotCreateEngineParams(params);
    this.policePostprocessingAvailable = PoliceAssets.postprocessingAvailable(context);
    if (this.policePostprocessingAvailable) {
      const pipeline = PoliceEnhancePipeline.create(context);
      pipeline.configurePersonNames(parseLexicon(this.params.extraParams['sysGeneralLexicon']));
      this.enhancePipeline = pipeline;
    } else {
      hilog.info(0x0000, 'AmphionDingqiao',
        'police postprocessing assets absent; final text is published unmodified');
    }
    this.asrEngine = preloadedEngine ??
      AmphionRuntime.create(context, languageOf(this.params.language), buildAsrConfig(context, this.params));
    this.engineCfgKey = this.computeEngineCfgKey(false, false, undefined);
    this.engineRecognizerCfgKey = this.computeRecognizerCfgKey(undefined);
    this.finishShutdownGate = new FinishShutdownGate((): void => this.releaseEngineResources());
    this.diagnosticEngineId = DiagnosticsModule.isEnabled() ? DiagnosticsModule.nextEngineId() : '';
    this.diagnostic('', 'ENGINE_CREATED');
  }

  private diagnostic(sessionId: string, event: string,
    fields?: Record<string, Object>): void {
    if (!DiagnosticsModule.isEnabled()) return;
    try {
      DiagnosticsModule.record(sessionId, this.diagnosticEngineId, event, fields ?? {});
    } catch (_ignored) {
      // Diagnostics are observational and must never enter the ASR control path.
    }
  }

  private beginDiagnosticSession(params: StartParams, voiceprintIdCount: number,
    verify: boolean, speakerVad: boolean): void {
    if (!DiagnosticsModule.isEnabled()) return;
    try {
      const config: Record<string, Object> = {};
      config['audioType'] = params.audioInfo.audioType;
      config['sampleRate'] = params.audioInfo.sampleRate;
      config['sampleBit'] = params.audioInfo.sampleBit;
      config['soundChannel'] = params.audioInfo.soundChannel;
      config['vadBeginMs'] = vadBeginMs(params) ?? -1;
      config['vadEndMs'] = vadEndMs(params);
      config['maxAudioDurationSec'] = numberParam(params.extraParams, 'maxAudioDuration', 0);
      config['enableVoiceprintVerification'] = verify;
      config['enableSpeakerVad'] = speakerVad;
      config['voiceprintIdCount'] = voiceprintIdCount;
      // 热词是引擎级参数（CreateEngineParams.extraParams.sysGeneralLexicon）。这里原本读
      // StartParams 上并不存在的 'hotwords'，诊断流里 hotwordCount 恒为 0，排查热词未生效时
      // 会被误导成「热词没传进来」。
      config['hotwordCount'] = parseLexicon(this.params.extraParams['sysGeneralLexicon']).length;
      DiagnosticsModule.beginSession(params.sessionId, this.diagnosticEngineId, config);
    } catch (_ignored) {
    }
  }

  private diagnosticResult(sessionId: string, result: SpeechRecognitionResult,
    rejectedBySpeakerVad: boolean = false): void {
    if (!DiagnosticsModule.isEnabled()) return;
    const fields: Record<string, Object> = {};
    fields['isFinal'] = result.isFinal;
    fields['isLast'] = result.isLast;
    fields['textChars'] = result.result.length;
    fields['text'] = result.result;
    fields['rejectedBySpeakerVad'] = rejectedBySpeakerVad;
    // Finals only. Role latency is read from these, and only a final carries a
    // stable utteranceId or a speaker, so recording them on every partial added
    // four dead fields to a thousand records a session: measured 14.6 MB of RSS
    // growth over a 100-cycle run against 45 MB with them.
    if (result.isFinal) {
      fields['utteranceId'] = result.utteranceId ?? '';
      fields['speakerIndex'] = result.speakerIndex;
      fields['secondarySpeakerIndexes'] = result.secondarySpeakerIndexes;
      fields['speakerConfidence'] = result.speakerConfidence;
    }
    fields['hasSpeakerSimilarity'] = result.speakerSimilarity !== undefined;
    if (result.speakerSimilarity !== undefined) {
      fields['speakerSimilarity'] = result.speakerSimilarity;
    }
    this.diagnostic(sessionId, 'CALLBACK_RESULT', fields);
  }

  // vadBegin/vadEnd/speaker 窗口均由 SessionConfig 覆盖；目标说话人能力和同步加载策略只需更新
  // engine/session 配置，只有 native endpoint rule3 变化时才必须重建 recognizer。
  private computeEngineCfgKey(withTargetSpeaker: boolean, withSpeakerVad: boolean,
    params?: StartParams): string {
    return endpointRecognizerConfigKey(withTargetSpeaker, withSpeakerVad, this.params.extraParams,
      params?.extraParams ?? {});
  }

  private computeRecognizerCfgKey(params?: StartParams): string {
    return endpointRecognizerRuntimeConfigKey(this.params.extraParams, params?.extraParams ?? {});
  }

  setListener(listener: RecognitionListener): void { this.listener = listener; }

  startListening(params: StartParams): void {
    this.ensureAlive();
    if (this.busy) {
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.ENGINE_BUSY, 'engine is busy');
      return;
    }
    const audioError = validateAudioInfo(params.audioInfo);
    if (audioError.length > 0) {
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, audioError);
      return;
    }
    const recognitionModeError = validateRecognitionMode(params);
    if (recognitionModeError.length > 0) {
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, recognitionModeError);
      return;
    }
    if (!isValidSessionId(params.sessionId)) {
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, 'sessionId must be non-empty alphanumeric/underscore/dash');
      return;
    }

    const verify = strictBooleanParam(params.extraParams, 'enableVoiceprintVerification', false);
    const speakerVad = strictBooleanParam(params.extraParams, 'enableSpeakerVad', false);
    const voiceprintIds = stringArrayParam(params.extraParams, 'voiceprintIds');
    let enhancementEnabled = false;
    try {
      enhancementEnabled = targetSpeakerEnhancementConfig(
        params.extraParams,
        voiceprintIds
      ).enabled;
    } catch (e) {
      this.listener?.onError?.(
        params.sessionId,
        DingqiaoErrorCode.START_LISTENING_FAILED,
        `${e}`
      );
      return;
    }
    let embedding: Float32Array | undefined;
    let registration: Float32Array | undefined;
    let speakerModelPath: string | undefined;
    if ((verify || speakerVad) && voiceprintIds.length === 0) {
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, 'voiceprintIds required when enableVoiceprintVerification=true or enableSpeakerVad=true');
      return;
    }
    if ((verify || speakerVad) && voiceprintIds.length > 0) {
      // Every path uses the same bundled rawfile identity, so registration, final verification,
      // preload, and Speaker VAD share one extractor pool entry without copying 40 MB on ArkTS.
      speakerModelPath = DingqiaoSpeakerModelAssets.bundledPath();
      const store = new VoiceprintStore(SpeechRecognizeSdk.getWorkPath());
      embedding = store.loadMergedEmbedding(voiceprintIds);
      this.voiceprintTemplates = [];
      for (let i = 0; i < voiceprintIds.length; i++) {
        const templates = store.loadTemplates(voiceprintIds[i]);
        if (templates.length > 0) {
          for (let t = 0; t < templates.length; t++) this.voiceprintTemplates.push(templates[t]);
        } else {
          const single = store.loadEmbedding(voiceprintIds[i]);
          if (single !== undefined) this.voiceprintTemplates.push(single);
        }
      }
      if (embedding === undefined) {
        this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.VOICEPRINT_NOT_FOUND, `voiceprint not found for ids: ${voiceprintIds.join(',')}`);
        return;
      }
      if (speakerVad) {
        try {
          if (languageOf(this.params.language) !== AsrLanguage.ZH_EN) {
            throw new Error('V95 Speaker VAD requires zh-CN/zh-en');
          }
          if (voiceprintIds.length !== 1) {
            throw new Error('V95 Speaker VAD requires one target voiceprint ID');
          }
          registration = store.loadRegistrationPcm(voiceprintIds[0]);
        } catch (e) {
          this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, `${e}`);
          return;
        }
      }
    }
    this.beginDiagnosticSession(params, voiceprintIds.length, verify, speakerVad);
    // Android builds the session with voiceprint capability whenever IDs are supplied, even if both
    // switches start disabled. This preserves setSpeakerVadEnabled(true) for a running session without
    // loading the model for ordinary sessions that have no voiceprint IDs.
    const configureTarget = hasVoiceprintCapability(verify, speakerVad, voiceprintIds.length);
    const useTarget = embedding !== undefined && (verify || speakerVad);
    let startGeneration: number = -1;
    let newEnhancer: TargetSpeakerEnhancer | undefined;

    try {
      if (configureTarget && speakerModelPath === undefined) {
        speakerModelPath = DingqiaoSpeakerModelAssets.bundledPath();
      }
      this.rebuildEngine(params, configureTarget, useTarget && speakerVad, speakerModelPath);
      if (enhancementEnabled && embedding !== undefined && speakerModelPath !== undefined) {
        newEnhancer = new TargetSpeakerEnhancer(
          this.context,
          speakerModelPath,
          embedding
        );
      }
      this.lastFinishedSessionId = '';
      this.lastAutoFinishedSessionId = '';
      this.currentSessionId = params.sessionId;
      this.finishRequested = false;
      this.finalResultSent = false;
      this.completeSent = false;
      this.partialRequested = params.extraParams['enablePartialResult'] !== false;
      // Speaker VAD only corrects committed finals. Partials stay speculative and continue to
      // follow the caller's enablePartialResult setting for API compatibility.
      this.partialEnabled = this.partialRequested;
      const pipeline = this.enhancePipeline;
      this.policeFinalSession = new PoliceFinalSession(
        pipeline !== undefined &&
          strictBooleanParam(params.extraParams, 'enablePoliceEnhancement', true),
        (rawText: string): PoliceFinalText => policeFinalTextOf(pipeline!.enhance(rawText))
      );
      this.maxAudioBytes = maxAudioBytesOf(params.extraParams);
      this.audioBytesWritten = 0;
      this.audioFramesWritten = 0;
      this.voiceprintIds = voiceprintIds;
      this.speechActive = false;
      this.targetSpeakerEnhancer = newEnhancer;
      this.targetSpeakerEnhancementEnabled = enhancementEnabled;
      this.busy = true;
      startGeneration = this.sessionStartGate.begin();
      const callback: AsrCallback = new DingqiaoAsrCallback(this, startGeneration);
      this.startingSession = true;
      this.cancelRequestedDuringStart = false;
      let createdSession: RecognitionSessionBackend;
      let originalSession: AsrSession | undefined;
      if (configureTarget) {
        const config = buildSessionConfig(params, configureTarget, configureTarget);
        const engine = this.asrEngine;
        const context = this.context;
        const threads = this.params.numThreads ?? 4;
        const acousticConfig = buildAsrConfig(context, this.params, params);
        const endpointPolicy = rule3Policy(this.params.extraParams, params.extraParams);
        const ceilingSec = endpointPolicy.enabled ? Math.min(25, endpointPolicy.minUtteranceSec) :
          Math.min(25, Math.max(5, longFormMaxUtteranceSec(params.extraParams) ?? 25));
        const language = languageOf(this.params.language);
        const workPath = SpeechRecognizeSdk.getWorkPath();
        const templates = this.voiceprintTemplates.slice();
        const factory = (enabled: boolean, backendCallback: AsrCallback): RecognitionSessionBackend => {
          if (enabled) {
            if (language !== AsrLanguage.ZH_EN || voiceprintIds.length !== 1) {
              throw new Error('V95 Speaker VAD requires zh-CN/zh-en and one target voiceprint ID');
            }
            const store = new VoiceprintStore(workPath);
            const targetPcm = registration ?? store.loadRegistrationPcm(voiceprintIds[0]);
            let targetTemplates = templates;
            if (targetTemplates.length === 0) {
              targetTemplates = store.loadTemplates(voiceprintIds[0]);
              if (targetTemplates.length === 0) {
                const targetEmbedding = store.loadEmbedding(voiceprintIds[0]);
                if (targetEmbedding !== undefined) targetTemplates = [targetEmbedding];
              }
            }
            if (strictBooleanParam(params.extraParams, 'parallelSpeakerVad', false) &&
              !strictBooleanParam(params.extraParams, 'dualFilmSpeakerVad', false)) {
              const runVerifier = new V95SpeakerVerifier(context, targetTemplates);
              const parallelOptions: ParallelTargetOptions = {
                modelDirectory: `${context.filesDir}/amphion-models/v155-local24-ac329`,
                registration: targetPcm,
                prepare: async (): Promise<void> => { await V95ModelAssets.ensureInstalled(context); },
                scoreRun: (wave: Float32Array): Promise<number | undefined> => runVerifier.score(wave),
                threshold: config.speakerVad?.threshold ?? 0.35,
              };
              return new ParallelTargetRecognitionSession(parallelOptions, backendCallback,
                (proxy: AsrCallback): AsrSession => engine.newSession(proxy, buildSessionConfig(params, false, false)));
            }
            const verifier = new V95SpeakerVerifier(context, targetTemplates);
            const v95Options: V95StreamingSessionOptions = {
              modelDirectory: `${context.filesDir}/amphion-models/v155-local24-ac329`,
              registration: targetPcm,
              enrollmentCache: store.loadFeatures(voiceprintIds[0]),
              persistEnrollment: (data: ArrayBuffer): void => { store.saveFeatures(voiceprintIds[0], data); },
              context: context,
              threads: 2,
              hotwords: acousticConfig.hotwords,
              hotwordsScore: acousticConfig.hotwordsScore,
              hotwordVocabPath: `${context.filesDir}/amphion-models/v155-local24-ac329/bbpe.vocab`,
              endpointSilenceMs: config.endpointSilenceMs,
              maxUtteranceSamples: Math.max(160, Math.round(ceilingSec * 16000)),
              initialSilenceTimeoutMs: config.initialSilenceTimeoutMs,
              scoreThreshold: config.speakerVad?.threshold,
              verify: verify,
              speakerVadEnabled: true,
              prepare: async (): Promise<void> => { await V95ModelAssets.ensureInstalled(context); },
              score: verify ? (samples: Float32Array): Promise<number | undefined> => verifier.score(samples) : undefined,
              normalize: (result: AsrResult): void => engine.normalizeExternalResult(result),
            };
            if (strictBooleanParam(params.extraParams, 'dualFilmSpeakerVad', false)) {
              v95Options.earlyPartialSnapshots = false;
              v95Options.targetEndpoints = strictBooleanParam(params.extraParams, 'targetSpeakerEndpoints', true);
              v95Options.sharedPreview = true;
              return new DualFilmRecognitionSession(v95Options, backendCallback);
            }
            return new CoreRecognitionSessionBackend(new V95StreamingSession(v95Options, backendCallback));
          }
          const baseline = engine.newSession(backendCallback, config);
          if (embedding !== undefined) {
            baseline.setTargetSpeaker(embedding);
            if (templates.length > 1) baseline.setTargetSpeakerTemplates(templates);
            baseline.setTargetSpeakerEnabled(verify);
          }
          return new CoreRecognitionSessionBackend(baseline);
        };
        const switchable = new SwitchableRecognitionSession(speakerVad, callback, factory);
        this.switchableSession = switchable;
        createdSession = switchable;
        switchable.start();
      } else {
        originalSession = this.asrEngine.newSession(
          callback, buildSessionConfig(params, configureTarget, configureTarget));
        createdSession = new CoreRecognitionSessionBackend(originalSession);
      }
      this.startingSession = false;
      if (this.cancelRequestedDuringStart || this.destroyed || !this.busy || this.currentSessionId !== params.sessionId) {
        // A synchronous native callback may let the customer start a replacement session before
        // newSession returns. Old construction cleanup must not invalidate that replacement.
        if (this.sessionStartGate.isCurrent(startGeneration)) this.sessionStartGate.reset();
        this.cancelRequestedDuringStart = false;
        createdSession.close();
        return;
      }
      this.session = createdSession;
      this.originalSession = originalSession;
      if (originalSession !== undefined && useTarget && embedding !== undefined) {
        originalSession.setTargetSpeaker(embedding);
        if (this.voiceprintTemplates.length > 1) {
          originalSession.setTargetSpeakerTemplates(this.voiceprintTemplates);
        }
        originalSession.setTargetSpeakerEnabled(verify);
        if (speakerVad) {
          originalSession.setSpeakerVadEnabled(true);
        }
      }
      if (newEnhancer !== undefined) {
        const enhancementGeneration = startGeneration;
        const observer: TargetSpeakerEnhancementObserver = {
          onOutput: (samples: Float32Array): void => {
            this.handleTargetSpeakerEnhancementOutput(
              enhancementGeneration,
              params.sessionId,
              samples
            );
          },
          onFinished: (): void => {
            this.handleTargetSpeakerEnhancementFinished(
              enhancementGeneration,
              params.sessionId
            );
          },
          onError: (message: string): void => {
            this.handleTargetSpeakerEnhancementError(
              enhancementGeneration,
              params.sessionId,
              message
            );
          },
          onMetrics: (processingMs: number, queuedChunks: number, maxQueuedChunks: number): void => {
            hilog.info(0x0000, 'TargetSpeakerEnhancement',
              'TARGET_SPEAKER_ENHANCEMENT|processingMs=%{public}d|queued=%{public}d|maxQueued=%{public}d',
              processingMs, queuedChunks, maxQueuedChunks);
          }
        };
        this.targetSpeakerEnhancementPipeline =
          new TargetSpeakerEnhancementPipeline(newEnhancer, observer);
      }
      const session = createdSession;
      const audioGeneration = startGeneration;
      const audioSessionId = params.sessionId;
      let processedAsrSamples: number = 0;
      this.audioDispatcher = new SessionAudioDispatcher({
        write: async (audio: ArrayBuffer): Promise<void> => {
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          await session.acceptPcmBytesAsync(audio);
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          processedAsrSamples += audio.byteLength / 2;
          this.speakerDiarizationSession?.asrAudioProcessed(processedAsrSamples);
        },
        writeFloat: async (samples: Float32Array): Promise<void> => {
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          await session.acceptPcmFloatAsync(samples);
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          processedAsrSamples += samples.length;
          this.speakerDiarizationSession?.asrAudioProcessed(processedAsrSamples);
        },
        requestFinish: (): void => {
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          session.requestStopFromCallback();
        },
        finish: async (): Promise<void> => {
          if (!this.ownsAudioSession(audioGeneration, audioSessionId, session)) return;
          await session.stopAsync();
        }
      }, (message: string): void => {
        this.handleAsrError(audioGeneration,
          new AsrError(AsrErrorCode.NATIVE_CRASH, `audio dispatch failed: ${message}`));
      }, DiagnosticsModule.isEnabled());
      if (params.speakerDiarization !== undefined) {
        const diarizationGeneration = startGeneration;
        const diarizationSessionId = params.sessionId;
        const maxSpeakers = validateSpeakerDiarizationConfig(params.speakerDiarization);
        const speakerIdentityMode =
          validateSpeakerIdentityMode(params.speakerDiarization?.speakerIdentityMode);
        const diarizationObserver = new SpeakerDiarizationSessionCallback(
          (update: SpeakerDiarizationUpdate): void => {
            if (!this.sessionStartGate.isCurrent(diarizationGeneration) ||
              this.currentSessionId !== diarizationSessionId) return;
            // Previews reach callers through this channel, so its cadence is the
            // role latency a caller actually sees; commits are a coarser echo.
            const fields: Record<string, Object> = {};
            fields['utteranceId'] = update.utteranceId;
            fields['revision'] = update.revision;
            fields['speakerIndex'] = update.speakerIndex;
            fields['beginTime'] = update.beginTime;
            fields['endTime'] = update.endTime;
            fields['listening'] = this.listener?.onSpeakerDiarizationUpdate !== undefined;
            this.diagnostic(diarizationSessionId, 'CALLBACK_DIARIZATION_UPDATE', fields);
            this.listener?.onSpeakerDiarizationUpdate?.(diarizationSessionId, update);
          },
          (diarizationResult: SpeakerDiarizationResult): void => {
            if (!this.sessionStartGate.isCurrent(diarizationGeneration) ||
              this.currentSessionId !== diarizationSessionId) return;
            if (!diarizationResult.isSessionFinal) {
              this.listener?.onSpeakerDiarizationResult?.(diarizationSessionId, diarizationResult);
              return;
            }
            this.speakerDiarizationFinishBarrier?.resolveSpeaker({
              degraded: diarizationResult.degraded,
              value: diarizationResult,
            });
          });
        // Engine-wide ASR QoS also lifts role work, one level below recognition.
        const diarizationPreviewMs = this.params.scheduling?.diarizationPreviewMs ?? 5000;
        const diarizationOptions: SortformerLocalClientOptions = {
          recognizerQos: this.params.scheduling?.qos,
          previewMs: diarizationPreviewMs,
        };
        // 'auto' is a request, not a placement: resolve it against the role
        // refresh cadence so the client, the diagnostics and the snapshot agree.
        // A chunk commits every 9.92 s, so a disabled preview is that cadence.
        const diarizationQos = resolveDiarizationQos(
          this.params.scheduling?.diarizationQos ?? 'auto',
          diarizationPreviewMs > 0 ? diarizationPreviewMs : 9920,
          this.params.scheduling?.displayMayTurnOff === true);
        if (diarizationQos !== 'inherit') {
          diarizationOptions.roleQos = diarizationQos;
        }
        // 声纹身份用 campplus：阈值与全部评测都在它上面做的（留一标定 34/34，对照 28/34），
        // 换成共享的 eres2net 会掉到 30/34 —— 不同嵌入模型之间阈值不可迁移。它也更小
        // （28.3 MB vs 39.6 MB），且客户不用声纹时 eres2net 本来不会加载，所以"复用省内存"
        // 在那种情况下不成立。campplus 已随 0.3.26 交付，开开关不需要新发资产。
        let speakerEmbed: SpeakerEmbedFn | undefined = undefined;
        if (speakerIdentityMode === 'voiceprint') {
          try {
            const identityModelPath = DingqiaoSpeakerModelAssets.complementaryDiarizationPath();
            const identityExtractor =
              AmphionRuntime.getOrCreateSpeakerExtractor(this.context, identityModelPath, 1);
            const identityEnroller =
              new SpeakerEnroller(identityModelPath, 1, this.context, identityExtractor);
            speakerEmbed = (samples: Float32Array): Float32Array | undefined => {
              try {
                return identityEnroller.enroll([samples], 16000);
              } catch (e) {
                return undefined;      // 单段失败只让该段留"未赋身份"，不拖垮会话
              }
            };
          } catch (e) {
            // 拿不到嵌入能力就回落到模型槽位，不让会话失败；调用方从 modelSpeakerIndex
            // 与 speakerIndex 相同可看出未生效。
            this.diagnostic(diarizationSessionId, 'DIARIZATION_IDENTITY_UNAVAILABLE',
              { 'error': `${e}` } as Record<string, Object>);
            speakerEmbed = undefined;
          }
        }
        try {
          this.speakerDiarizationSession = new SpeakerDiarizationSession(
            this.context,
            SpeechRecognizeSdk.getWorkPath(),
            maxSpeakers,
            diarizationObserver,
            DiagnosticsModule.isEnabled() ? (event: string, fields: Record<string, Object>): void => {
              this.diagnostic(diarizationSessionId, event, fields);
            } : undefined,
            diarizationOptions,
            120000,
            speakerEmbed);
        } catch (e) {
          this.speakerDiarizationSession = new DegradedSpeakerDiarizationSession(
            diarizationObserver, SpeakerDiarizationDegradedReason.STORAGE_UNAVAILABLE,
            `speaker diarization initialization failed: ${e}`);
        }
        const diarizationController = this.speakerDiarizationSession;
        this.speakerDiarizationFinishBarrier = new SpeakerDiarizationFinishBarrier(
          SPEAKER_DIARIZATION_FINISH_DEADLINE_MS,
          (output: SpeakerDiarizationFinishOutput<SpeechRecognitionResult, SpeakerDiarizationResult>): void => {
            this.completeSpeakerDiarizationSession(
              diarizationGeneration, diarizationSessionId, output);
          },
          SPEAKER_DIARIZATION_SALVAGE_RESERVE_MS,
          (): void => { diarizationController?.salvage(); });
      }
      this.switchableSession?.publish();
      if (this.sessionStartGate.publishSession(startGeneration)) {
        this.diagnostic(params.sessionId, 'SESSION_PUBLISHED');
        this.deliverSessionStarted(startGeneration);
      }
    } catch (e) {
      this.startingSession = false;
      const ownsFailedStart = startGeneration < 0 || this.sessionStartGate.isCurrent(startGeneration);
      // A replacement started from a synchronous callback owns both state and subsequent listener
      // traffic. Suppress the superseded start's cleanup and error after ownership has moved on.
      if (!ownsFailedStart) return;
      this.cancelRequestedDuringStart = false;
      newEnhancer?.close();
      this.tearDownSession();
      if (DiagnosticsModule.isEnabled()) {
        const fields: Record<string, Object> = {};
        fields['errorCode'] = DingqiaoErrorCode.START_LISTENING_FAILED;
        fields['messageChars'] = `${e}`.length;
        this.diagnostic(params.sessionId, 'CALLBACK_ERROR', fields);
      }
      this.listener?.onError?.(params.sessionId, DingqiaoErrorCode.START_LISTENING_FAILED, `${e}`);
    }
  }

  writeAudio(sessionId: string, audio: ArrayBuffer): void {
    this.ensureAlive();
    if (!this.busy || this.session === undefined) {
      if (!this.busy && sessionId === this.lastAutoFinishedSessionId) return;
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.NOT_LISTENING, 'startListening not succeeded');
      return;
    }
    if (sessionId !== this.currentSessionId) {
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR, 'sessionId mismatch');
      return;
    }
    if (audio.byteLength === 0) return;
    if (!isSupportedAudioFrameBytes(audio.byteLength)) {
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR, 'audio frame must be 640 bytes');
      return;
    }
    if (this.finishRequested) return;
    if (DiagnosticsModule.isEnabled()) {
      try {
        // Validated public input seam. Capture is bounded memory-only; no file I/O occurs here.
        DiagnosticsModule.captureAudio(sessionId, audio);
      } catch (_ignored) {
      }
    }
    const session = this.session;
    const generation = this.sessionStartGate.currentGeneration();
    // Reserve the frame before entering native code. A customer callback can synchronously write a
    // second frame; it must see the first frame in the same session's max-duration accounting.
    // A replacement session resets this counter during startListening, so the old reservation cannot
    // leak across generations.
    this.audioBytesWritten += audio.byteLength;
    this.speakerDiarizationSession?.append(audio);
    if (DiagnosticsModule.isEnabled()) this.audioFramesWritten += 1;
    if (this.targetSpeakerEnhancementPipeline !== undefined) {
      this.targetSpeakerEnhancementPipeline.append(pcm16ToFloat(audio));
    } else {
      this.audioDispatcher?.write(audio);
    }
    if (DiagnosticsModule.isEnabled()) {
      const queueState = this.audioDispatcher?.diagnosticState() ?? {};
      DiagnosticsModule.setQueueState(queueState);
      if (this.audioFramesWritten === 1 || this.audioFramesWritten % 50 === 0) {
        const fields: Record<string, Object> = {};
        fields['frames'] = this.audioFramesWritten;
        fields['audioBytesWritten'] = this.audioBytesWritten;
        fields['audioQueueDepth'] = queueState['audioQueueDepth'] ?? -1;
        fields['maxAudioQueueDepth'] = queueState['maxAudioQueueDepth'] ?? -1;
        fields['nativeCallsInFlight'] = queueState['nativeCallsInFlight'] ?? -1;
        this.diagnostic(sessionId,
          this.audioFramesWritten === 1 ? 'AUDIO_FIRST_FRAME' : 'AUDIO_PROGRESS', fields);
      }
    }
    // Keep max-duration ownership pinned to the session that reserved this frame. A concurrent
    // cancel/restart must never let an old reservation auto-stop the replacement session.
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.session !== session || this.currentSessionId !== sessionId) return;
    if (!this.finishRequested && this.maxAudioBytes > 0 && this.audioBytesWritten >= this.maxAudioBytes) {
      // 达到单会话上限是正常的生命周期终止，不是错误：等价于自动 finish，
      // flush 出最终 onResult + onComplete 并清理会话，使引擎可被再次 startListening。
      this.finishRequested = true;
      this.lastFinishedSessionId = sessionId;
      this.lastAutoFinishedSessionId = sessionId;
      this.requestSpeakerDiarizationFinish();
      if (DiagnosticsModule.isEnabled()) {
        const fields: Record<string, Object> = {};
        fields['reason'] = 'maxAudioDuration';
        fields['audioBytesWritten'] = this.audioBytesWritten;
        this.diagnostic(sessionId, 'AUTO_FINISH_REQUESTED', fields);
      }
      if (this.targetSpeakerEnhancementPipeline !== undefined) {
        this.targetSpeakerEnhancementPipeline.finish();
      } else {
        this.audioDispatcher?.finish();
      }
    }
  }

  setSpeakerVadEnabled(enabled: boolean): void {
    this.ensureAlive();
    if (this.session === undefined || !this.busy) return;
    const sessionId = this.currentSessionId;
    if (this.switchableSession !== undefined) {
      try {
        if (enabled) {
          if (languageOf(this.params.language) !== AsrLanguage.ZH_EN || this.voiceprintIds.length !== 1) {
            throw new Error('V95 Speaker VAD requires zh-CN/zh-en and one target voiceprint ID');
          }
          new VoiceprintStore(SpeechRecognizeSdk.getWorkPath()).loadRegistrationPcm(this.voiceprintIds[0]);
        }
        const switchable = this.switchableSession;
        const generation = this.sessionStartGate.currentGeneration();
        this.audioDispatcher?.control((): void => {
          if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
          switchable.setSpeakerVadEnabled(enabled);
          this.listener?.onEvent?.(sessionId, DingqiaoEventCode.SPEAKER_VAD_CHANGED,
            `speaker vad ${enabled ? 'enabled' : 'disabled'}.`);
        });
      } catch (e) {
        this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR, `${e}`);
      }
      return;
    }
    const session = this.originalSession;
    if (session === undefined) return;
    if (!enabled && this.targetSpeakerEnhancementEnabled) {
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR,
        'speaker VAD cannot be disabled while target speaker enhancement is active');
      return;
    }
    try {
      if (enabled) {
        const embedding = new VoiceprintStore(SpeechRecognizeSdk.getWorkPath()).loadMergedEmbedding(this.voiceprintIds);
        if (embedding === undefined) {
          this.listener?.onError?.(sessionId, DingqiaoErrorCode.VOICEPRINT_NOT_FOUND, 'voiceprint not found for speaker VAD');
          return;
        }
        session.setTargetSpeaker(embedding);
        if (this.voiceprintTemplates.length > 1) {
          session.setTargetSpeakerTemplates(this.voiceprintTemplates);
        }
      }
      session.setSpeakerVadEnabled(enabled);
      this.listener?.onEvent?.(sessionId, DingqiaoEventCode.SPEAKER_VAD_CHANGED, `speaker vad ${enabled ? 'enabled' : 'disabled'}.`);
    } catch (e) {
      if (this.originalSession === session) {
        try {
          session.setSpeakerVadEnabled(false);
        } catch (_ignored) {
        }
      }
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR, `setSpeakerVadEnabled failed: ${e}`);
    }
  }

  finish(sessionId: string): void {
    this.ensureAlive();
    // stop() 在 Harmony 上可同步回调并清空会话。记住最近正常结束的 session，
    // 让紧随其后的重复 finish 与 Android 的异步完成窗口保持同样的幂等语义。
    if (!this.busy && sessionId === this.lastFinishedSessionId) {
      this.diagnostic(sessionId, 'DUPLICATE_FINISH_IGNORED');
      return;
    }
    if (!this.busy || sessionId !== this.currentSessionId || this.session === undefined) {
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.FINISH_FAILED, 'finish failed');
      return;
    }
    if (this.finishRequested) return;
    this.finishRequested = true;
    this.lastFinishedSessionId = sessionId;
    this.requestSpeakerDiarizationFinish();
    if (DiagnosticsModule.isEnabled()) {
      const fields: Record<string, Object> = {};
      fields['audioBytesWritten'] = this.audioBytesWritten;
      this.diagnostic(sessionId, 'FINISH_REQUESTED', fields);
      DiagnosticsModule.setQueueState(this.audioDispatcher?.diagnosticState() ?? {});
    }
    if (this.targetSpeakerEnhancementPipeline !== undefined) {
      this.targetSpeakerEnhancementPipeline.finish();
    } else {
      this.audioDispatcher?.finish();
    }
  }

  cancel(sessionId: string): void {
    this.ensureAlive();
    if (!this.busy || sessionId !== this.currentSessionId) {
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.CANCEL_FAILED, 'cancel failed');
      return;
    }
    if (this.startingSession && this.session === undefined) {
      this.diagnostic(sessionId, 'CANCEL_REQUESTED');
      this.cancelRequestedDuringStart = true;
      this.resetSessionState();
      return;
    }
    this.diagnostic(sessionId, 'CANCEL_REQUESTED');
    if (DiagnosticsModule.isEnabled()) {
      DiagnosticsModule.setQueueState(this.audioDispatcher?.diagnosticState() ?? {});
    }
    this.tearDownSession();
  }

  isBusy(): boolean { return this.busy; }

  // Kept off the customer interface; the delivery cold-load harness uses this to reject a
  // misleading "fast" sample when optional punctuation construction silently degraded.
  isPunctuationLoaded(): boolean { return this.asrEngine.isPunctuationLoaded(); }

  shutdown(): void {
    if (this.destroyed) return;
    this.destroyed = true;
    this.diagnostic(this.currentSessionId, 'SHUTDOWN_REQUESTED');
    if (this.finishShutdownGate.request(this.busy && this.finishRequested)) return;
  }

  private releaseEngineResources(): void {
    this.tearDownSession();
    this.asrEngine.close();
    this.enhancePipeline?.close();
  }

  private deliverFinal(generation: number, result: AsrResult): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.currentSessionId.length === 0 || this.completeSent) return;
    const sessionId = this.currentSessionId;
    const payload = new SpeechRecognitionResult();
    payload.isFinal = true;
    payload.isLast = result.isLast;
    payload.speakerSimilarity = result.speakerScore;
    if (this.targetSpeakerEnhancementEnabled) payload.targetSpeakerEnhancementApplied = true;
    // beginTime/endTime from token timestamps (seconds -> ms), aligned with Android dispatchResult.
    const ts = result.timestamps;
    if (ts.length > 0) {
      payload.beginTime = Math.round(ts[0] * 1000);
      payload.endTime = Math.round(ts[ts.length - 1] * 1000);
    }
    this.finalResultSent = true;
    const finalSession = this.policeFinalSession;
    if (finalSession === undefined) return;
    finalSession.dispatch(
      payload,
      result.text,
      (provenance?: PoliceTextProvenance): void => {
        const diarization = this.speakerDiarizationSession;
        if (diarization === undefined) {
          this.diagnosticResult(sessionId, payload);
          this.listener?.onResult?.(sessionId, payload);
          return;
        }
        // Record after the session decorates: the speaker fields are attached
        // here, so a snapshot taken earlier shows -1 for every final and reads
        // as though roles never reach the caller.
        diarization.observeAsrFinal(payload, result, provenance);
        this.diagnosticResult(sessionId, payload);
        if (payload.isLast) {
          this.speakerDiarizationFinishBarrier?.resolveAsr(payload);
        } else {
          this.listener?.onResult?.(sessionId, payload);
          diarization.asrFinalDelivered(result);
        }
      },
      (): void => {
        if (this.speakerDiarizationSession !== undefined) return;
        if (this.sessionStartGate.isCurrent(generation) && this.currentSessionId === sessionId) {
          this.completeCurrentSession(generation);
        }
      }
    );
  }

  private completeCurrentSession(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation) || this.completeSent) return;
    const sessionId = this.currentSessionId;
    if (sessionId.length === 0) return;
    this.completeSent = true;
    this.tearDownSession();
    try {
      this.diagnostic(sessionId, 'CALLBACK_COMPLETE');
      this.listener?.onComplete?.(sessionId, 'recognize complete');
    } finally {
      this.finishShutdownGate.settle();
    }
  }

  private requestSpeakerDiarizationFinish(confirmedInitialSilence: boolean = false): void {
    const diarization = this.speakerDiarizationSession;
    if (diarization === undefined) return;
    this.speakerDiarizationFinishBarrier?.begin();
    diarization.finish(confirmedInitialSilence);
  }

  // One line per session on the AmphionMetrics channel, so a slow finish names
  // its own dominant term on a release build instead of being inferred from the
  // total. Three terms matter: stop to the ASR tail, which the deadline cannot
  // shorten; stop to drained, which is the window backlog inference still owed;
  // and the last commit's clustering cost. The backlog and pending-commit
  // counts say which of the three the next field report has to explain.
  private reportDiarizationFinish(sessionId: string,
    result: SpeakerDiarizationResult): void {
    if (runtimeLogLevel === AmphionLogLevel.NONE) return;
    const barrier = this.speakerDiarizationFinishBarrier;
    const diarization = this.speakerDiarizationSession;
    if (barrier === undefined || diarization === undefined) return;
    const wait = barrier.timings();
    const progress = diarization.finishProgress();
    console.info('[AmphionMetrics] ' +
      `kind=DIARIZATION_FINISH sessionId=${sessionId}` +
      ` stopToAsrTailMs=${wait.stopToAsrTailMs}` +
      ` stopToDrainedMs=${progress.stopToDrainedMs}` +
      ` stopToResultMs=${wait.stopToSpeakerMs}` +
      ` asrTailToResultMs=${wait.asrTailToSpeakerMs}` +
      ` deadlineMs=${SPEAKER_DIARIZATION_FINISH_DEADLINE_MS}` +
      ` salvageReserveMs=${SPEAKER_DIARIZATION_SALVAGE_RESERVE_MS}` +
      ` timedOut=${wait.timedOut} salvaged=${wait.salvaged}` +
      ` stopToSalvageMs=${wait.stopToSalvageMs}` +
      ` backlogWindowsAtStop=${progress.backlogWindowsAtStop}` +
      ` pendingCommitsAtStop=${progress.pendingCommitsAtStop}` +
      ` inferredWindows=${progress.inferredWindows}` +
      ` lastCommitClusterMs=${progress.lastCommitClusterMs}` +
      ` inferenceEndMs=${progress.inferenceEndMs}` +
      ` audioEndMs=${progress.audioEndMs}` +
      ` encoderBackend=${progress.encoderBackend}` +
      ` degraded=${result.degraded} degradedReason=${result.degradedReason}` +
      ` speakerCount=${result.speakerCount}`);
  }

  private completeSpeakerDiarizationSession(generation: number, sessionId: string,
    output: SpeakerDiarizationFinishOutput<SpeechRecognitionResult, SpeakerDiarizationResult>): void {
    if (!this.sessionStartGate.isCurrent(generation) || this.completeSent ||
      this.currentSessionId !== sessionId) return;
    const diarization = this.speakerDiarizationSession;
    if (diarization === undefined) return;
    const diarizationResult = output.speaker ??
      diarization.bestResult(SpeakerDiarizationDegradedReason.FINISH_TIMEOUT,
        'speaker diarization finish timeout');
    if (output.degraded && !diarizationResult.degraded) {
      diarizationResult.degraded = true;
      diarizationResult.degradedReason = SpeakerDiarizationDegradedReason.FINISH_TIMEOUT;
      diarizationResult.degradedMessage = 'speaker diarization finish timeout';
    }
    diarizationResult.isSessionFinal = true;
    this.reportDiarizationFinish(sessionId, diarizationResult);
    diarization.decoratePayload(output.asr);
    this.listener?.onResult?.(sessionId, output.asr);
    if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
    this.listener?.onSpeakerDiarizationResult?.(sessionId, diarizationResult);
    if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
    this.completeCurrentSession(generation);
  }

  private resetSessionState(): void {
    this.session = undefined;
    this.originalSession = undefined;
    this.switchableSession = undefined;
    this.audioDispatcher = undefined;
    this.busy = false;
    this.currentSessionId = '';
    this.finishRequested = false;
    this.finalResultSent = false;
    this.completeSent = false;
    this.policeFinalSession = undefined;
    this.voiceprintIds = [];
    this.speechActive = false;
    this.targetSpeakerEnhancementPipeline = undefined;
    this.targetSpeakerEnhancer = undefined;
    this.targetSpeakerEnhancementEnabled = false;
    this.speakerDiarizationSession = undefined;
    this.speakerDiarizationFinishBarrier?.dispose();
    this.speakerDiarizationFinishBarrier = undefined;
    this.sessionStartGate.reset();
  }

  private tearDownSession(): void {
    const oldSession = this.session;
    const oldAudioDispatcher = this.audioDispatcher;
    const oldPipeline = this.targetSpeakerEnhancementPipeline;
    const oldEnhancer = this.targetSpeakerEnhancer;
    const oldDiarization = this.speakerDiarizationSession;
    oldPipeline?.cancel();
    oldAudioDispatcher?.cancel();
    this.resetSessionState();
    oldDiarization?.cleanup();
    oldEnhancer?.close();
    oldSession?.close();
  }

  private handleTargetSpeakerEnhancementOutput(generation: number, sessionId: string,
    samples: Float32Array): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.currentSessionId !== sessionId || this.finishRequested &&
      this.targetSpeakerEnhancementPipeline === undefined) return;
    this.audioDispatcher?.writeFloat(samples);
  }

  private handleTargetSpeakerEnhancementFinished(generation: number, sessionId: string): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.currentSessionId !== sessionId || !this.finishRequested) return;
    this.audioDispatcher?.finish();
  }

  private handleTargetSpeakerEnhancementError(generation: number, sessionId: string,
    message: string): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.currentSessionId !== sessionId) return;
    this.tearDownSession();
    try {
      this.listener?.onError?.(
        sessionId,
        DingqiaoErrorCode.RECOGNITION_ERROR,
        `target speaker enhancement failed: ${message}`
      );
    } finally {
      this.finishShutdownGate.settle();
    }
  }

  private rebuildEngine(params: StartParams, withTargetSpeaker: boolean, withSpeakerVad: boolean,
    speakerModelPath?: string): void {
    const newKey = this.computeEngineCfgKey(withTargetSpeaker, withSpeakerVad, params);
    if (newKey === this.engineCfgKey) {
      // 会话配置未变(纯 ASR 反复开始/结束):复用已加载的引擎与模型,避免每次点"开始识别"重载模型卡 3~4 秒。
      return;
    }
    const newRecognizerKey = this.computeRecognizerCfgKey(params);
    const nextConfig = buildAsrConfig(this.context, this.params, params,
      withTargetSpeaker, withSpeakerVad, speakerModelPath);
    if (newRecognizerKey === this.engineRecognizerCfgKey) {
      // Target-speaker capability is consumed by AsrEngine/AsrSession, not OnlineRecognizer.
      // Reconfigure the existing engine so a first voiceprint/Speaker-VAD session cannot trigger a
      // second synchronous ASR model load after createEngineAsync has already loaded custom hotwords.
      this.asrEngine.reconfigureTargetSpeaker(nextConfig.targetSpeaker);
      this.engineCfgKey = newKey;
      return;
    }
    // 先建新引擎、成功后再关旧引擎:create() 可能抛(模型加载 / 鉴权失败)。若先 close 再 create,
    // create 抛出后旧引擎已被关闭而 engineCfgKey 仍是旧值 —— 下次相同配置的 startListening 会 early-return
    // 复用这个已关闭的引擎(newSession on closed engine)→ native use-after-close 崩溃且不可恢复。
    // create-before-close 保证 create 抛出时旧引擎仍可用、engineCfgKey 不变。create() 复用池化 recognizer,不会重载大模型。
    const next = AmphionRuntime.create(this.context, languageOf(this.params.language), nextConfig);
    this.asrEngine.close();
    this.asrEngine = next;
    this.engineCfgKey = newKey;
    this.engineRecognizerCfgKey = newRecognizerKey;
  }

  handlePartial(generation: number, text: string): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy || this.currentSessionId.length === 0) return;
    if (!this.partialEnabled || text.length === 0) return;
    const result = new SpeechRecognitionResult();
    result.isFinal = false;
    result.isLast = false;
    result.result = text;
    if (this.targetSpeakerEnhancementEnabled) result.targetSpeakerEnhancementApplied = true;
    this.diagnosticResult(this.currentSessionId, result);
    this.listener?.onResult?.(this.currentSessionId, result);
  }

  handleSpeechBegin(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy || this.currentSessionId.length === 0) return;
    this.speechActive = true;
    this.diagnostic(this.currentSessionId, 'CALLBACK_SPEECH_BEGIN');
    this.listener?.onEvent?.(this.currentSessionId, DingqiaoEventCode.SPEECH_BEGIN, 'speech started.');
  }

  handleInitialSilenceTimeout(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy ||
      this.finishRequested || this.session === undefined) return;
    const sessionId = this.currentSessionId;
    this.finishRequested = true;
    this.lastFinishedSessionId = sessionId;
    this.lastAutoFinishedSessionId = sessionId;
    this.requestSpeakerDiarizationFinish(true);
    if (DiagnosticsModule.isEnabled()) {
      const fields: Record<string, Object> = {};
      fields['reason'] = 'vadBegin';
      this.diagnostic(sessionId, 'AUTO_FINISH_REQUESTED', fields);
    }
    this.targetSpeakerEnhancementPipeline?.cancel();
    this.audioDispatcher?.finish();
  }

  private ownsAudioSession(generation: number, sessionId: string, session: RecognitionSessionBackend): boolean {
    return this.sessionStartGate.isCurrent(generation) && this.busy &&
      this.session === session && this.currentSessionId === sessionId;
  }

  handleEndpoint(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy || this.currentSessionId.length === 0) return;
    if (!this.speechActive) return;
    this.speechActive = false;
    this.diagnostic(this.currentSessionId, 'CALLBACK_SPEECH_END');
    this.listener?.onEvent?.(this.currentSessionId, DingqiaoEventCode.SPEECH_END, 'speech stopped.');
  }

  handleFinalResult(generation: number, result: AsrResult): void {
    if (!this.sessionStartGate.isCurrent(generation)) return;
    this.deliverFinal(generation, result);
  }

  handleFinalRejected(generation: number, result: AsrResult): void {
    if (!this.sessionStartGate.isCurrent(generation) || !this.busy || this.currentSessionId.length === 0) return;
    const sessionId = this.currentSessionId;
    // Speaker VAD dropped a non-target span. Publish an empty final after the speculative partial so
    // callers can close that endpoint without committing the rejected transcription.
    const detail = result.speakerScore !== undefined ? `score=${result.speakerScore.toFixed(2)}` : 'target speaker absent';
    this.listener?.onEvent?.(sessionId, DingqiaoEventCode.SPEAKER_VAD_REJECTED, `speaker vad rejected: ${detail}`);
    if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
    const payload = new SpeechRecognitionResult();
    payload.isFinal = true;
    payload.isLast = result.isLast;
    payload.result = '';
    payload.speakerSimilarity = result.speakerScore;
    if (this.targetSpeakerEnhancementEnabled) payload.targetSpeakerEnhancementApplied = true;
    this.finalResultSent = true;
    const diarization = this.speakerDiarizationSession;
    if (diarization !== undefined) {
      diarization.observeAsrFinal(payload, result);
      this.diagnosticResult(sessionId, payload, true);
      if (payload.isLast) {
        this.speakerDiarizationFinishBarrier?.resolveAsr(payload);
      } else {
        this.listener?.onResult?.(sessionId, payload);
        diarization.asrFinalDelivered(result);
      }
      return;
    }
    this.diagnosticResult(sessionId, payload, true);
    this.listener?.onResult?.(sessionId, payload);
    if (rejectedFinalCompletesSession(result.isLast)) {
      if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
      this.completeCurrentSession(generation);
    }
  }

  handleAsrError(generation: number, error: AsrError): void {
    if (!this.sessionStartGate.isCurrent(generation)) return;
    const sessionId = this.currentSessionId;
    this.tearDownSession();
    try {
      if (DiagnosticsModule.isEnabled()) {
        const fields: Record<string, Object> = {};
        fields['errorCode'] = DingqiaoErrorCode.RECOGNITION_ERROR;
        fields['nativeErrorCode'] = error.code;
        fields['messageChars'] = error.message.length;
        this.diagnostic(sessionId, 'CALLBACK_ERROR', fields);
      }
      this.listener?.onError?.(sessionId, DingqiaoErrorCode.RECOGNITION_ERROR, `${error.code}: ${error.message}`);
    } finally {
      this.finishShutdownGate.settle();
    }
  }

  handleSessionStarted(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation)) return;
    if (!this.sessionStartGate.observeNativeStarted(generation)) return;
    this.deliverSessionStarted(generation);
  }

  private deliverSessionStarted(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation)) return;
    const sessionId = this.currentSessionId;
    if (!this.busy || this.session === undefined || sessionId.length === 0) return;
    this.diagnostic(sessionId, 'CALLBACK_START');
    this.listener?.onStart?.(sessionId, 'startListening success.');
  }

  handleSessionStopped(generation: number): void {
    if (!this.sessionStartGate.isCurrent(generation)) return;
    if (this.finishRequested) {
      const sessionId = this.currentSessionId;
      setTimeout((): void => {
        if (!this.sessionStartGate.isCurrent(generation) || !this.busy || !this.finishRequested ||
          this.completeSent || this.currentSessionId !== sessionId) return;
        // The real tail may be waiting for speaker decoration. A fallback must
        // not replace that payload while the speaker worker is still draining.
        if (this.speakerDiarizationFinishBarrier?.hasAsrTail() === true) return;
        const result = new SpeechRecognitionResult();
        result.isFinal = true;
        result.isLast = true;
        result.result = '';
        if (this.targetSpeakerEnhancementEnabled) result.targetSpeakerEnhancementApplied = true;
        this.finalResultSent = true;
        if (this.speakerDiarizationSession !== undefined) {
          const asrTail = new AsrResult();
          asrTail.isLast = true;
          this.speakerDiarizationSession.observeAsrFinal(result, asrTail);
          this.diagnosticResult(sessionId, result);
          this.speakerDiarizationFinishBarrier?.resolveAsr(result);
        } else {
          this.diagnosticResult(sessionId, result);
          this.listener?.onResult?.(sessionId, result);
          if (!this.sessionStartGate.isCurrent(generation) || this.currentSessionId !== sessionId) return;
          this.completeCurrentSession(generation);
        }
      }, STOP_FALLBACK_DELAY_MS);
    } else {
      this.tearDownSession();
    }
  }

  private ensureAlive(): void {
    if (this.destroyed) throw new Error('engine destroyed');
  }

}

class DingqiaoAsrCallback implements AsrCallback {
  private owner: DingqiaoRecognitionEngineImpl;
  private startGeneration: number;

  constructor(owner: DingqiaoRecognitionEngineImpl, startGeneration: number) {
    this.owner = owner;
    this.startGeneration = startGeneration;
  }

  onSpeechBegin(): void {
    this.owner.handleSpeechBegin(this.startGeneration);
  }

  onInitialSilenceTimeout(): void {
    this.owner.handleInitialSilenceTimeout(this.startGeneration);
  }

  onPartial(text: string): void {
    this.owner.handlePartial(this.startGeneration, text);
  }

  onEndpoint(): void {
    this.owner.handleEndpoint(this.startGeneration);
  }

  onFinalResult(result: AsrResult): void {
    this.owner.handleFinalResult(this.startGeneration, result);
  }

  onFinalRejected(result: AsrResult): void {
    this.owner.handleFinalRejected(this.startGeneration, result);
  }

  onError(error: AsrError): void {
    this.owner.handleAsrError(this.startGeneration, error);
  }

  onSessionStarted(): void {
    this.owner.handleSessionStarted(this.startGeneration);
  }

  onSessionStopped(): void {
    this.owner.handleSessionStopped(this.startGeneration);
  }
}

export interface LicenseDeviceIdProvider {
  getDeviceSerial(context: Context): string | undefined;
}

// 设备 SN 提供者(对齐 Android DingqiaoDeviceIdProvider):读设备序列号供 license SN 白名单校验。
// 读取 deviceInfo.serial 需要 ohos.permission.sec.ACCESS_UDID(系统/特权权限);普通 Demo 读不到 -> 返回 undefined。
class SystemDeviceIdProvider implements LicenseDeviceIdProvider {
  getDeviceSerial(_context: Context): string | undefined {
    try {
      const sn = deviceInfo.serial;
      return sn !== undefined && sn.length > 0 ? sn : undefined;
    } catch (e) {
      return undefined;
    }
  }
}

// Keep the public Dingqiao provider type independent from the core HAR's emitted API type.
// The explicit adapter also prevents core package type identity from leaking to customers.
class CoreDeviceIdProviderAdapter implements AmphionDeviceIdProvider {
  private delegate: LicenseDeviceIdProvider;

  constructor(delegate: LicenseDeviceIdProvider) {
    this.delegate = delegate;
  }

  getDeviceSerial(context: Context): string | undefined {
    try {
      return this.delegate.getDeviceSerial(context);
    } catch (e) {
      // 设备标识不可读统一落到 License 的 device mismatch 状态，避免 provider 异常逃逸为兜底错误。
      return undefined;
    }
  }
}

// license expiresAt("YYYY-MM-DD")→ epoch ms(当日 00:00:00 UTC),对齐安卓 toExpireTimeMillis
// (LocalDate.parse(x).atStartOfDay().toInstant(UTC))。空/非法返回 -1。
function expireTimeMillisFromClaim(expiresAt: string | undefined): number {
  if (expiresAt === undefined || expiresAt.trim().length === 0) return -1;
  const ms = new Date(`${expiresAt.trim()}T00:00:00Z`).getTime();
  return Number.isNaN(ms) ? -1 : ms;
}

// 剩余天数,对齐安卓 toRemainingDays(ChronoUnit.DAYS.between(now(UTC), expiry))。
// 两端都取当日 00:00:00 UTC,差为整数天;已过期返回负数(与安卓一致,不夹取到 0)。空/非法返回 -1。
function remainingDaysFromClaim(expiresAt: string | undefined): number {
  if (expiresAt === undefined || expiresAt.trim().length === 0) return -1;
  const expMs = new Date(`${expiresAt.trim()}T00:00:00Z`).getTime();
  if (Number.isNaN(expMs)) return -1;
  const todayMs = new Date(`${new Date().toISOString().substring(0, 10)}T00:00:00Z`).getTime();
  return Math.round((expMs - todayMs) / 86400000);
}

export class SpeechRecognizeSdk {
  private static context?: Context;
  private static workPath: string = '';
  private static licenseInfo?: LicenseInfo;
  private static deviceIdProvider?: LicenseDeviceIdProvider;
  private static activatedLicenseText?: string;
  private static licenseRequests: LatestRequestGate = new LatestRequestGate();
  private static runtimePreparation: RuntimePreparationState = new RuntimePreparationState();

  /** Uses the host provider for device-bound licenses; privileged hosts may omit it to use hardware SN. */
  static init(context: Context, deviceIdProvider?: LicenseDeviceIdProvider): void {
    if (SpeechRecognizeSdk.context !== undefined &&
      (SpeechRecognizeSdk.context !== context || SpeechRecognizeSdk.deviceIdProvider !== deviceIdProvider)) {
      SpeechRecognizeSdk.invalidateRuntime();
      SpeechRecognizeSdk.activatedLicenseText = undefined;
      SpeechRecognizeSdk.licenseInfo = undefined;
      SpeechRecognizeSdk.licenseRequests.invalidate();
    }
    SpeechRecognizeSdk.context = context;
    SpeechRecognizeSdk.deviceIdProvider = deviceIdProvider;
    DiagnosticsModule.setRootPath(context.filesDir);
    if (DiagnosticsModule.isBuildEnabled()) {
      try {
        DiagnosticsModule.setDeliveredModelManifest(
          context.resourceManager.getRawFileContentSync('amphion-models/manifest.json'));
      } catch (_ignored) {
      }
    }
  }

  static setWorkPath(path: string): void {
    if (path.trim().length === 0) throw new Error('workPath must not be empty');
    if (!fs.accessSync(path)) fs.mkdirSync(path, true);
    SpeechRecognizeSdk.workPath = path;
  }

  /** Sets the Runtime log threshold. Call before prepareRuntime to include initialization logs. */
  static setLogLevel(logLevel: AmphionLogLevel): void {
    runtimeLogLevel = logLevel;
  }

  /**
   * @deprecated Retained for source compatibility with the 0.3.7 Debug SDK. Diagnostics are
   * compile-time controlled in 0.3.8, so this method intentionally has no runtime effect.
   */
  static configureDiagnostics(_options: DiagnosticOptions): void {
  }

  /** Export is asynchronous and unavailable in normal debug/release builds. */
  static exportDiagnostics(callback: DiagnosticExportCallback): void {
    Promise.resolve()
      .then((): string => DiagnosticsModule.export())
      .then((path: string): void => callback.onSuccess(path))
      .catch((e: Object): void => callback.onError(
        DingqiaoErrorCode.INTERNAL_ERROR,
        `exportDiagnostics failed: ${e}`
      ));
  }

  static setLicense(licensePath: string, callback: LicenseActivationCallback): void {
    const context = SpeechRecognizeSdk.context;
    if (context === undefined) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, 'SpeechRecognizeSdk.init must be called first');
      return;
    }
    // 每次调用都参与 latest-wins；即使新请求的文件路径本身无效，也不能让更早的异步校验稍后覆盖状态。
    const requestGeneration = SpeechRecognizeSdk.licenseRequests.begin();
    if (licensePath.length === 0) {
      callback.onError(DingqiaoErrorCode.LICENSE_FILE_UNREADABLE, 'licensePath is empty');
      return;
    }
    if (!fs.accessSync(licensePath)) {
      callback.onError(DingqiaoErrorCode.LICENSE_FILE_UNREADABLE, `license file not found: ${licensePath}`);
      return;
    }
    let licenseText = '';
    try {
      licenseText = readTextFile(licensePath);
    } catch (e) {
      callback.onError(DingqiaoErrorCode.LICENSE_FILE_UNREADABLE, `license file not readable: ${e}`);
      return;
    }
    // 完整鉴权是异步的，但只校验并缓存授权；Runtime 必须由 prepareRuntime 显式拉起。
    SpeechRecognizeSdk.activateLicense(context, licenseText, callback, requestGeneration);
  }

  private static async activateLicense(
    context: Context,
    licenseText: string,
    callback: LicenseActivationCallback,
    requestGeneration: number
  ): Promise<void> {
    const provider = SpeechRecognizeSdk.deviceIdProvider ?? new SystemDeviceIdProvider();
    const options = SpeechRecognizeSdk.buildRuntimeOptions(licenseText, provider);
    let status: AmphionLicenseStatus;
    try {
      // 与 Runtime.init 共用完整的单遍校验：结构/feature/有效期/maintenance/sdkMajor/ECDSA/SN。
      // validateLicense 无副作用，不会提前创建 Runtime 或模型。
      status = await AmphionRuntime.validateLicense(context, options);
    } catch (e) {
      if (!SpeechRecognizeSdk.licenseRequests.isCurrent(requestGeneration)) {
        callback.onError(DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED,
          'setLicense superseded by a newer request');
        return;
      }
      const info = new LicenseInfo();
      info.status = 2;
      info.expireTime = -1;
      info.remainingDays = -1;
      info.authorizedFeatures = [];
      SpeechRecognizeSdk.recordLicenseFailureIfInactive(info);
      callback.onError(DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED, `license validation failed: ${e}`);
      return;
    }
    if (!SpeechRecognizeSdk.licenseRequests.isCurrent(requestGeneration)) {
      callback.onError(DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED,
        'setLicense superseded by a newer request');
      return;
    }

    const code = status.valid ? 0 : mapLicenseErrorCode(status.errorCode);
    const info = SpeechRecognizeSdk.licenseInfoFromStatus(status, code);
    if (!status.valid) {
      SpeechRecognizeSdk.recordLicenseFailureIfInactive(info);
      callback.onError(code, status.message);
      return;
    }

    // 新授权只有在完整校验成功后才替换旧状态；替换授权会使旧 Runtime/模型失效。
    try {
      await SpeechRecognizeSdk.invalidateRuntimeAsync();
    } catch (e) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED,
        `Runtime release failed: ${e}`);
      return;
    }
    if (!SpeechRecognizeSdk.licenseRequests.isCurrent(requestGeneration)) {
      callback.onError(DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED,
        'setLicense superseded by a newer request');
      return;
    }
    SpeechRecognizeSdk.activatedLicenseText = licenseText;
    SpeechRecognizeSdk.licenseInfo = info;
    const result = new LicenseActivationResult();
    result.errorCode = 0;
    result.errorMessage = '';
    result.remainingDays = info.remainingDays;
    result.authorizedFeatures = info.authorizedFeatures;
    callback.onResult(result);
  }

  private static buildRuntimeOptions(licenseText: string,
    provider: LicenseDeviceIdProvider): AmphionOptions {
    const options = new AmphionOptions();
    options.logLevel = runtimeLogLevel;
    options.license = licenseText;
    options.deviceIdProvider = new CoreDeviceIdProviderAdapter(provider);
    return options;
  }

  private static licenseInfoFromStatus(status: AmphionLicenseStatus, code: number): LicenseInfo {
    const info = new LicenseInfo();
    info.status = status.valid ? 0 :
      (code === DingqiaoErrorCode.LICENSE_EXPIRED ? 1 :
        (code === DingqiaoErrorCode.LICENSE_DEVICE_MISMATCH ? 3 : 2));
    info.expireTime = status.valid ? expireTimeMillisFromClaim(status.expiresAt) : -1;
    info.remainingDays = status.valid ? remainingDaysFromClaim(status.expiresAt) : -1;
    info.authorizedFeatures = status.valid ? status.features.slice() : [];
    return info;
  }

  private static recordLicenseFailureIfInactive(info: LicenseInfo): void {
    // setLicense 是原子替换：已有可用授权时，失败的新授权不能破坏正在使用的旧授权/Runtime。
    if (SpeechRecognizeSdk.activatedLicenseText === undefined) {
      SpeechRecognizeSdk.licenseInfo = info;
    }
  }

  static getLicenseInfo(): LicenseInfo {
    if (SpeechRecognizeSdk.licenseInfo === undefined) {
      throw new DingqiaoSdkError(DingqiaoErrorCode.LICENSE_NOT_SET, 'license not set');
    }
    return SpeechRecognizeSdk.licenseInfo;
  }

  // ---- Runtime / 模型加载 ------------------------------------------------------------------
  // 与 Android 鼎桥 SDK 对齐：prepareRuntime 准备 Runtime，并把默认中英 ASR 配置加载进模型池；
  // 同时准备 V95 Speaker VAD 权重；createEngine 对同配置复用模型。注册条件仍归具体 session。

  /**
   * 准备 SDK Runtime，并预加载默认中英识别模型和 V95 Speaker VAD 后端。调用前必须先成功 setLicense；初始化和模型
   * 预加载幂等且 single-flight，并发调用共享同一任务。
   */
  static prepareRuntime(callback: PrepareRuntimeCallback): void {
    const context = SpeechRecognizeSdk.context;
    if (context === undefined) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, 'SpeechRecognizeSdk.init must be called first');
      return;
    }
    const licenseText = SpeechRecognizeSdk.activatedLicenseText;
    const licenseInfo = SpeechRecognizeSdk.licenseInfo;
    if (licenseText === undefined || licenseInfo === undefined) {
      callback.onError(DingqiaoErrorCode.LICENSE_NOT_SET,
        'setLicense must succeed before prepareRuntime');
      return;
    }
    if (licenseInfo.status !== 0) {
      const errorCode = licenseInfo.status === 1 ? DingqiaoErrorCode.LICENSE_EXPIRED :
        (licenseInfo.status === 3 ? DingqiaoErrorCode.LICENSE_DEVICE_MISMATCH :
          DingqiaoErrorCode.LICENSE_INVALID);
      callback.onError(errorCode, 'cached license is no longer valid; call setLicense again');
      return;
    }
    if (AmphionRuntime.isReleasePending() || SpeakerDiarizationRuntimeLeaseRegistry.isReleasePending()) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED,
        'Runtime release is still draining an active session');
      return;
    }
    let defaultConfig: AsrConfig;
    try {
      defaultConfig = buildAsrConfig(context, new CreateEngineParams());
    } catch (e) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, `prepareRuntime failed: ${e}`);
      return;
    }
    if (AmphionRuntime.isRuntimeReady() && SpeechRecognizeSdk.runtimePreparation.isDefaultModelPrepared() &&
      (defaultConfig.deferRecognizer || AmphionRuntime.isModelPrepared(AsrLanguage.ZH_EN, defaultConfig)) &&
      V95StreamingSession.isModelPrepared(`${context.filesDir}/amphion-models/v155-local24-ac329`, 2)) {
      callback.onReady();
      return;
    }
    const snapshot: RuntimePreparationSnapshot = SpeechRecognizeSdk.runtimePreparation.snapshot();
    let task = SpeechRecognizeSdk.runtimePreparation.activeTask();
    if (task === undefined) {
      const provider = SpeechRecognizeSdk.deviceIdProvider ?? new SystemDeviceIdProvider();
      task = AmphionRuntime.init(context, SpeechRecognizeSdk.buildRuntimeOptions(licenseText, provider))
        .then((): Promise<void> => {
          if (!SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(snapshot)) {
            throw new Error('prepareRuntime cancelled by unloadRuntime');
          }
          if (!SpeechRecognizeSdk.runtimePreparation.isModelCurrent(snapshot)) {
            throw new Error('prepareRuntime cancelled by unloadModel');
          }
          return AmphionRuntime.preloadAsync(context, [AsrLanguage.ZH_EN], defaultConfig);
        })
        .then((): Promise<void> => {
          if (!SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(snapshot) ||
            !SpeechRecognizeSdk.runtimePreparation.isModelCurrent(snapshot)) {
            throw new Error('prepareRuntime cancelled before V95 preload');
          }
          return SpeechRecognizeSdk.prepareSpeakerVadBackend(context, 4);
        })
        .catch(async (e: Object): Promise<void> => {
          if (SpeechRecognizeSdk.runtimePreparation.markPrepareFailed(snapshot)) {
            try {
              await AmphionRuntime.releaseAsync();
            } catch (cleanupError) {
              throw new Error(`${e}; Runtime cleanup failed: ${cleanupError}`);
            }
          }
          throw new Error(`${e}`);
        });
      SpeechRecognizeSdk.runtimePreparation.publishTask(task);
    }
    const observedTask = task;
    observedTask
      .then((): void => {
        if (!SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(snapshot) || !AmphionRuntime.isRuntimeReady()) {
          callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, 'prepareRuntime cancelled by unloadRuntime');
          return;
        }
        if (!SpeechRecognizeSdk.runtimePreparation.isModelCurrent(snapshot)) {
          callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, 'prepareRuntime cancelled by unloadModel');
          return;
        }
        SpeechRecognizeSdk.runtimePreparation.markPrepared(snapshot);
        SpeechRecognizeSdk.runtimePreparation.clearTask(observedTask);
        callback.onReady();
      })
      .catch((e: Object): void => {
        const message = `${e}`;
        const licenseCode = mapLicenseErrorCode(extractAsrErrorCode(message));
        const errorCode = licenseCode === DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED ?
          DingqiaoErrorCode.ENGINE_NOT_INITIALIZED : licenseCode;
        // unloadRuntime 保留的是上次激活快照；重新 prepare 时会再次完整验权。若授权在此期间
        // 过期/失效，同步刷新公开状态。generation + 文本双重检查防止旧 Promise 覆盖新授权。
        if (licenseCode !== DingqiaoErrorCode.LICENSE_ACTIVATION_FAILED &&
          SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(snapshot) &&
          SpeechRecognizeSdk.activatedLicenseText === licenseText) {
          const failedInfo = new LicenseInfo();
          failedInfo.status = licenseCode === DingqiaoErrorCode.LICENSE_EXPIRED ? 1 :
            (licenseCode === DingqiaoErrorCode.LICENSE_DEVICE_MISMATCH ? 3 : 2);
          failedInfo.expireTime = -1;
          failedInfo.remainingDays = -1;
          failedInfo.authorizedFeatures = [];
          SpeechRecognizeSdk.licenseInfo = failedInfo;
        }
        callback.onError(errorCode, `prepareRuntime failed: ${message}`);
      })
      .finally((): void => {
        SpeechRecognizeSdk.runtimePreparation.clearTask(observedTask);
      });
  }

  /**
   * L2:从内存卸载模型(recognizer / punctuation / voiceprint extractor / vad),运行时保留常驻。
   * SDK 包内及 workPath 中的模型文件、已注册声纹 embedding 都是持久数据,不会被删除。下次使用只重付
   * 内存模型加载,无需重建运行时。
   */
  static unloadModel(): void {
    SpeechRecognizeSdk.runtimePreparation.invalidateModel();
    if (!SpeakerDiarizationRuntimeLeaseRegistry.hasActiveLeases()) {
      AmphionRuntime.unloadModel();
      return;
    }
    void SpeakerDiarizationRuntimeLeaseRegistry.beginRelease().then((): void => {
      try { AmphionRuntime.unloadModel(); } finally { SpeakerDiarizationRuntimeLeaseRegistry.endRelease(); }
    });
  }

  /**
   * L1:卸载 SDK 运行时框架资源,重置为未初始化态。若模型仍在,模型跟随卸载(release 内部先 unloadModel)。
   * 已激活授权会保留；再次使用只需 prepareRuntime，无需重新 setLicense。native .so 由 OS 保留映射。
   */
  static unloadRuntime(): void {
    SpeechRecognizeSdk.invalidateRuntime();
  }

  private static invalidateRuntime(): void {
    SpeechRecognizeSdk.runtimePreparation.invalidateRuntime();
    // Promise 不可取消；清掉 wrapper 引用并让 core generation 拒绝旧任务提交。
    if (!SpeakerDiarizationRuntimeLeaseRegistry.hasActiveLeases()) {
      AmphionRuntime.release();
      return;
    }
    void SpeakerDiarizationRuntimeLeaseRegistry.beginRelease().then((): void => {
      try { AmphionRuntime.release(); } finally { SpeakerDiarizationRuntimeLeaseRegistry.endRelease(); }
    });
  }

  private static async invalidateRuntimeAsync(): Promise<void> {
    SpeechRecognizeSdk.runtimePreparation.invalidateRuntime();
    await SpeakerDiarizationRuntimeLeaseRegistry.beginRelease();
    try {
      await AmphionRuntime.releaseAsync();
    } finally {
      SpeakerDiarizationRuntimeLeaseRegistry.endRelease();
    }
  }

  // L2:若模型未加载则加载,若已加载则复用(不重复加载模型)、只建会话。复用由 AmphionRuntime 的按语言+
  // 配置池化实现:同配置命中池;unloadModel 后池空 → 重新冷加载。需先成功 setLicense，再完成
  // prepareRuntime，否则内部 checkInitialized 抛错。
  static createEngine(params: CreateEngineParams): SpeechRecognitionEngine {
    if (SpeechRecognizeSdk.context === undefined) throw new Error('SpeechRecognizeSdk.init must be called first');
    return new DingqiaoRecognitionEngineImpl(SpeechRecognizeSdk.context, params);
  }

  static createEngineAsync(params: CreateEngineParams, callback: CreateEngineCallback): void {
    const context = SpeechRecognizeSdk.context;
    if (context === undefined) {
      callback.onError(DingqiaoErrorCode.ENGINE_NOT_INITIALIZED, 'SpeechRecognizeSdk.init must be called first');
      return;
    }
    try {
      const paramsSnapshot = snapshotCreateEngineParams(params);
      const language: AsrLanguage = languageOf(paramsSnapshot.language);
      const config: AsrConfig = buildAsrConfig(context, paramsSnapshot);
      const preparation = SpeechRecognizeSdk.runtimePreparation.snapshot();
      const speakerVadReady = language === AsrLanguage.ZH_EN ?
        SpeechRecognizeSdk.prepareSpeakerVadBackend(context, paramsSnapshot.numThreads ?? 4) : Promise.resolve();
      speakerVadReady
        .then((): Promise<AsrEngine> => {
          if (!SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(preparation) ||
            !SpeechRecognizeSdk.runtimePreparation.isModelCurrent(preparation)) {
            throw new Error('createEngineAsync cancelled during V95 preload');
          }
          return AmphionRuntime.createAsync(context, language, config);
        })
        .then((engine: AsrEngine): void => {
          if (!SpeechRecognizeSdk.runtimePreparation.isRuntimeCurrent(preparation) ||
            !SpeechRecognizeSdk.runtimePreparation.isModelCurrent(preparation)) {
            engine.close();
            throw new Error('createEngineAsync cancelled by unload');
          }
          callback.onSuccess(new DingqiaoRecognitionEngineImpl(context, paramsSnapshot, engine));
        })
        .catch((e: Object): void => {
          callback.onError(DingqiaoErrorCode.CREATE_ENGINE_FAILED, `${e}`);
        });
    } catch (e) {
      callback.onError(DingqiaoErrorCode.CREATE_ENGINE_FAILED, `${e}`);
    }
  }

  private static prepareSpeakerVadBackend(context: Context, threads: number): Promise<void> {
    return V95StreamingSession.preload({
      modelDirectory: `${context.filesDir}/amphion-models/v155-local24-ac329`,
      threads: 2,
      prepare: async (): Promise<void> => { await V95ModelAssets.ensureInstalled(context); }
    });
  }

  private static checkRegistration(params: VoiceprintRegisterParams): VoiceprintRegisterResult | undefined {
    const result = new VoiceprintRegisterResult();
    const audioError = validateAudioInfo(params.audioInfo);
    if (audioError !== '') {
      result.status = DingqiaoErrorCode.VOICEPRINT_REGISTER_FAILED;
      result.message = audioError;
      return result;
    }
    if (params.samplePaths.length < DINGQIAO_VOICEPRINT_MIN_SAMPLES) {
      result.status = DingqiaoErrorCode.VOICEPRINT_SAMPLE_COUNT;
      result.message = `sample count must be >= ${DINGQIAO_VOICEPRINT_MIN_SAMPLES}`;
      return result;
    }
    for (let i = 0; i < params.samplePaths.length; i++) {
      const path = params.samplePaths[i];
      if (!fs.accessSync(path)) {
        result.status = DingqiaoErrorCode.VOICEPRINT_REGISTER_FAILED;
        result.message = `sample not found: ${path}`;
        return result;
      }
      const durationMs = fileDurationMs(path);
      if (durationMs < DINGQIAO_VOICEPRINT_MIN_SEC * 1000 ||
        durationMs > DINGQIAO_VOICEPRINT_MAX_SEC * 1000) {
        result.status = DingqiaoErrorCode.VOICEPRINT_SAMPLE_DURATION;
        result.message = `sample duration must be ${DINGQIAO_VOICEPRINT_MIN_SEC}s..` +
          `${DINGQIAO_VOICEPRINT_MAX_SEC}s: ${path}`;
        return result;
      }
    }
    return undefined;
  }
  static async prepareEnrollment(id: string): Promise<void> {
    const context = SpeechRecognizeSdk.context;
    if (context === undefined) throw new Error('SDK not initialized');
    const store = new VoiceprintStore(SpeechRecognizeSdk.workPath);
    const pcm = store.loadRegistrationPcm(id);
    await V95StreamingSession.preload({
      modelDirectory: `${context.filesDir}/amphion-models/v155-local24-ac329`,
      threads: 2,
      prepare: async (): Promise<void> => { await V95ModelAssets.ensureInstalled(context); }
    }, pcm, store.loadFeatures(id), (data: ArrayBuffer): void => { store.saveFeatures(id, data); });
  }
  static registerVoiceprint(params: VoiceprintRegisterParams): VoiceprintRegisterResult {
    const invalid = SpeechRecognizeSdk.checkRegistration(params);
    if (invalid !== undefined) return invalid;
    const result = new VoiceprintRegisterResult();
    try {
      const context = SpeechRecognizeSdk.context;
      if (context === undefined) throw new Error('SpeechRecognizeSdk.init must be called first');
      const modelPath = DingqiaoSpeakerModelAssets.bundledPath();
      // Reuse the shared, pooled extractor so registration warms the SAME instance the recognition
      // path uses — the ~38 MB eres2net load is paid here (where a wait is expected) and start
      // recognition stays instant.
      const extractor = AmphionRuntime.getOrCreateSpeakerExtractor(context, modelPath, 1);
      const enroller = new SpeakerEnroller(modelPath, 1, context, extractor);

      // 每份样本的独立模板：短指令的判别力靠它（合并质心会稀释，见缺陷 #97）。
      const templates = enroller.enrollFileTemplates(params.samplePaths);
      const embedding = enroller.mergeTemplates(templates);
      enroller.close();
      // Persist to {workPath}/voiceprints/{id}; auto-generated id is returned to the caller and
      // later passed back via StartParams.extraParams.voiceprintIds for the recognition session.
      const store = new VoiceprintStore(SpeechRecognizeSdk.workPath);
      const id = store.saveVoiceprint(params.samplePaths, embedding, templates, context);
      SpeechRecognizeSdk.prepareEnrollment(id).catch((): void => { console.warn('V155 enrollment deferred'); });
      result.voiceprintId = {};
      result.voiceprintId[id] = baseName(params.samplePaths[0]);
      result.status = 0;
      result.message = 'registered';
    } catch (e) {
      result.status = DingqiaoErrorCode.VOICEPRINT_REGISTER_FAILED;
      result.message = `${e}`;
    }
    return result;
  }

  static async registerVoiceprintAsync(params: VoiceprintRegisterParams): Promise<VoiceprintRegisterResult> {
    const invalid = SpeechRecognizeSdk.checkRegistration(params);
    if (invalid !== undefined) return invalid;
    const result = new VoiceprintRegisterResult();
    try {
      const context = SpeechRecognizeSdk.context;
      if (context === undefined) throw new Error('SpeechRecognizeSdk.init must be called first');
      const modelPath = DingqiaoSpeakerModelAssets.bundledPath();
      // Reuse the shared, pooled extractor so registration warms the SAME instance the recognition
      // path uses — the ~38 MB eres2net load is paid here (where a wait is expected) and start
      // recognition stays instant.
      const extractor = AmphionRuntime.getOrCreateSpeakerExtractor(context, modelPath, 1);
      const enroller = new SpeakerEnroller(modelPath, 1, context, extractor);

      // 每份样本的独立模板：短指令的判别力靠它（合并质心会稀释，见缺陷 #97）。
      const templates = await enroller.templatesAsync(params.samplePaths);
      const embedding = enroller.mergeTemplates(templates);
      enroller.close();
      // Persist to {workPath}/voiceprints/{id}; auto-generated id is returned to the caller and
      // later passed back via StartParams.extraParams.voiceprintIds for the recognition session.
      const store = new VoiceprintStore(SpeechRecognizeSdk.workPath);
      const id = store.saveVoiceprint(params.samplePaths, embedding, templates, context);
      try { await SpeechRecognizeSdk.prepareEnrollment(id); }
      catch (err) { store.deleteVoiceprint(id); throw new Error(String(err)); }
      result.voiceprintId = {};
      result.voiceprintId[id] = baseName(params.samplePaths[0]);
      result.status = 0;
      result.message = 'registered';
    } catch (e) {
      result.status = DingqiaoErrorCode.VOICEPRINT_REGISTER_FAILED;
      result.message = `${e}`;
    }
    return result;
  }

  static deleteVoiceprint(voiceprintId: string): boolean {
    if (!new VoiceprintStore(SpeechRecognizeSdk.workPath).deleteVoiceprint(voiceprintId)) {
      throw new DingqiaoSdkError(DingqiaoErrorCode.VOICEPRINT_NOT_FOUND, `voiceprint not found: ${voiceprintId}`);
    }
    return true;
  }

  static getWorkPath(): string { return SpeechRecognizeSdk.workPath; }

  /**
   * 本包是否集成警务后处理（术语 / 车牌 / 派出所归一化与人名纠正）。
   *
   * 「无警务后处理」交付包不随包发行后处理资产，此时 enablePoliceEnhancement 传 true
   * 也不生效，调用方据此决定是否展示相关开关。读不到资产清单时按集成处理，既有交付包
   * 的行为不变。
   *
   * 调用方只依赖 amphion_dingqiao，所以这里代为转发 —— 警务模块是本 HAR 的内部依赖，
   * 不单独交付，调用方不能直接 import。
   */
  static isPoliceEnhancementAvailable(context: Context): boolean {
    return PoliceAssets.postprocessingAvailable(context);
  }

  /**
   * Preload + warm the voiceprint extractor. Final-only verification already loads it in the
   * background; explicit preload removes its final-result wait and Speaker VAD cold-start cost.
   * Idempotent (no-op once pooled). Returns false if Runtime is not ready or model loading fails.
   * Registration already warms the same pool, so this mainly covers the app-restart case
   * (model on disk + voiceprint registered, but the in-memory pool is cold). Synchronous - call it
   * only at a caller-chosen non-critical moment.
   */
  static preloadVoiceprintModel(): boolean {
    try {
      const context = SpeechRecognizeSdk.context;
      if (context === undefined) return false;
      const modelPath = DingqiaoSpeakerModelAssets.bundledPath();
      AmphionRuntime.getOrCreateSpeakerExtractor(context, modelPath, 1);
      return true;
    } catch (e) {
      return false;
    }
  }

}
