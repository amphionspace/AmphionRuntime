import { AsrSchedulingConfig } from 'amphion_asr';

export class AudioInfo {
  audioType: string = 'pcm';
  sampleRate: number = 16000;
  sampleBit: number = 16;
  soundChannel: number = 1;
}

export class CreateEngineParams {
  /**
   * Engine-wide; changing these fields after createEngine has no effect. With
   * speaker diarization, its own workers follow scheduling.qos one level lower.
   */
  scheduling?: AsrSchedulingConfig;
  numThreads?: number;
  language: string = 'zh-CN';
  online: number = 1;
  extraParams: Record<string, Object> = {};
}

export class SpeakerDiarizationConfig {
  /** Stable speaker indexes are limited to 0...(maxSpeakers - 1). */
  maxSpeakers: number = 4;
  /**
   * 角色身份由谁决定。0.3.27 起默认 'voiceprint'：按发言段的声纹嵌入分配身份；设为 'model' 回退到
   * 0.3.26 行为（沿用 Sortformer 的到达顺序槽位）。
   *
   * 'voiceprint' 改用声纹嵌入按发言段判身份，用于 Sortformer 把不同的人并进同一槽位的场景
   * （依次发言时主机实测 10 组仅 4 组正确，真机同口径 10/10 复现）。打开后 `speakerIndex`
   * 由声纹身份给出，原始模型槽位仍保留在 `modelSpeakerIndex`，便于现场对比与回退。
   */
  speakerIdentityMode: string = 'voiceprint';
}

export class StartParams {
  sessionId: string = '';
  audioInfo: AudioInfo = new AudioInfo();
  extraParams: Record<string, Object> = {};
  /** Undefined disables speaker diarization; a config instance enables it. */
  speakerDiarization?: SpeakerDiarizationConfig;
}

export class SpeechRecognitionResult {
  isFinal: boolean = false;
  isLast: boolean = false;
  result: string = '';
  beginTime?: number;
  endTime?: number;
  speakerSimilarity?: number;
  targetSpeakerEnhancementApplied?: boolean;
  /** Stable only for final utterances when speaker diarization is enabled. */
  utteranceId?: string;
  /** -1 means unassigned; assigned speakers use stable zero-based indexes. */
  speakerIndex: number = -1;
  secondarySpeakerIndexes: number[] = [];
  /** Assignment score in [0, 1], not a calibrated probability. */
  speakerConfidence: number = 0;
}

export class SpeakerDiarizationUpdate {
  utteranceId: string = '';
  revision: number = 0;
  speakerIndex: number = -1;
  secondarySpeakerIndexes: number[] = [];
  beginTime: number = 0;
  endTime: number = 0;
  confidence: number = 0;
}

export class SpeakerTextSpan {
  /** UTF-16 offsets into the containing DiarizedUtterance's rawText and text. */
  sourceBegin: number = 0;
  sourceEnd: number = 0;
  textBegin: number = 0;
  textEnd: number = 0;
  speakerIndex: number = -1;
  secondarySpeakerIndexes: number[] = [];
  confidence: number = 0;
  overlap: boolean = false;
  speakerInferred: boolean = false;
}

export class DiarizedUtterance {
  /** First original ASR final of this item. Adjacent finals of the same
   * confirmed speaker are joined into one item; see sourceUtteranceIds. */
  sourceUtteranceId: string = '';
  /** Every original ASR final this item covers, in time order. A split
   * mixed-speaker final can appear in more than one item. */
  sourceUtteranceIds: string[] = [];
  utteranceId: string = '';
  rawText: string = '';
  text: string = '';
  beginTime: number = 0;
  endTime: number = 0;
  speakerIndex: number = -1;
  /** For speakerIndex=-1, observed sentence participants, not a confirmed text owner.
   * Multiple speakers or overlap keep speakerIndex=-1 and confidence=0.
   * speakerTurns retains the original acoustic intervals. */
  secondarySpeakerIndexes: number[] = [];
  confidence: number = 0;
  overlap: boolean = false;
  /** Includes bounded UNKNOWN backfill; confidence is 0 and speakerTurns remains unchanged. */
  speakerInferred: boolean = false;
  /** Exact text ownership, independent of the whole-sentence summary. Empty
   * when provenance is unavailable. Not acoustic turns or paragraph boundaries. */
  speakerTextSpans: SpeakerTextSpan[] = [];
}

export class SpeakerTurn {
  beginTime: number = 0;
  endTime: number = 0;
  speakerIndex: number = -1;
  /**
   * Sortformer 的原始到达顺序槽位索引。`speakerIdentityMode='voiceprint'` 时 `speakerIndex`
   * 由声纹身份覆盖，这里保留模型自己的判断，便于现场对比与回退；'model' 模式下两者相同。
   *
   * 只在 `speakerTurns`（声学真值）上提供。句级的 `DiarizedUtterance` 暂不带它：那要穿过
   * 整条文本聚合链路，而留一个永远是 -1 的字段比没有更误导；按时间与 speakerTurns 对齐即可。
   */
  modelSpeakerIndex: number = -1;
  secondarySpeakerIndexes: number[] = [];
  confidence: number = 0;
  overlap: boolean = false;
}

export enum SpeakerDiarizationDegradedReason {
  NONE = 0,
  INFERENCE_UNAVAILABLE = 1,
  MODEL_UNAVAILABLE = 2,
  INFERENCE_TIMEOUT = 3,
  FINISH_TIMEOUT = 4,
  STORAGE_UNAVAILABLE = 5,
  SPEAKER_LIMIT_EXCEEDED = 6,
}

export class SpeakerDiarizationResult {
  windowIndex: number = 0;
  windowBeginTime: number = 0;
  windowEndTime: number = 0;
  isSessionFinal: boolean = false;
  utterances: DiarizedUtterance[] = [];
  speakerTurns: SpeakerTurn[] = [];
  speakerCount: number = 0;
  /**
   * Where the speaker encoder actually ran: 'npu', 'cpu', or '' before the first
   * window. Requesting 'auto' can land on either, and the CPU path costs about an
   * order of magnitude more per window, which is what makes a long meeting miss
   * the finish budget and report FINISH_TIMEOUT. Read it to tell a slow device
   * from a slow meeting.
   */
  encoderBackend: string = '';
  degraded: boolean = false;
  degradedReason: SpeakerDiarizationDegradedReason = SpeakerDiarizationDegradedReason.NONE;
  degradedMessage?: string;
  inferenceMs: number = 0;
  rtf: number = 0;
}

export class VoiceprintRegisterParams {
  voiceprintId: string = '';
  samplePaths: string[] = [];
  audioInfo: AudioInfo = new AudioInfo();
}

export class VoiceprintRegisterResult {
  voiceprintId: Record<string, string> = {};
  status: number = 0;
  message: string = '';
}

export class LicenseInfo {
  status: number = 0;
  expireTime: number = -1;
  remainingDays: number = -1;
  authorizedFeatures: string[] = [];
}

export class LicenseActivationResult {
  errorCode: number = 0;
  errorMessage: string = '';
  remainingDays?: number;
  authorizedFeatures?: string[];
}

export interface RecognitionListener {
  onStart?(sessionId: string, eventMessage?: string): void;
  onEvent?(sessionId: string, eventCode: number, message: string): void;
  onResult?(sessionId: string, result: SpeechRecognitionResult): void;
  onSpeakerDiarizationUpdate?(sessionId: string, update: SpeakerDiarizationUpdate): void;
  onSpeakerDiarizationResult?(sessionId: string, result: SpeakerDiarizationResult): void;
  onComplete?(sessionId: string, eventMessage?: string): void;
  onError?(sessionId: string, errorCode: number, message: string): void;
}

export interface SpeechRecognitionEngine {
  setListener(listener: RecognitionListener): void;
  startListening(params: StartParams): void;
  writeAudio(sessionId: string, audio: ArrayBuffer): void;
  finish(sessionId: string): void;
  cancel(sessionId: string): void;
  setSpeakerVadEnabled(enabled: boolean): void;
  isBusy(): boolean;
  shutdown(): void;
}

export interface CreateEngineCallback {
  onSuccess(engine: SpeechRecognitionEngine): void;
  onError(errorCode: number, message: string): void;
}

export interface LicenseActivationCallback {
  onResult(result: LicenseActivationResult): void;
  onError(errorCode: number, message: string): void;
}

/**
 * Runtime 和默认中英模型就绪回调。onReady 在默认模型进入共享池后触发；重复
 * prepareRuntime 复用已准备的模型，并发调用共享同一次准备任务。
 */
export interface PrepareRuntimeCallback {
  onReady(): void;
  onError(errorCode: number, message: string): void;
}

/** @deprecated Diagnostics behavior is selected by the HAR build mode in 0.3.8. */
export class DiagnosticMode {
  static readonly BASIC: string = 'BASIC';
  static readonly CUSTOMER_SUPPORT: string = 'CUSTOMER_SUPPORT';
  static readonly FAILURE_ONLY: string = 'FAILURE_ONLY';
}

/**
 * @deprecated Kept for 0.3.7 Debug SDK source compatibility. In 0.3.8 these values do not
 * change capture behavior; use the dedicated Diagnostics SDK to enable diagnostics.
 */
export class DiagnosticOptions {
  enabled: boolean = false;
  mode: string = DiagnosticMode.BASIC;
  captureAudio: boolean = false;
  includeRecognitionText: boolean = false;
  maxSessionAudioSec: number = 300;
  failureRingAudioSec: number = 20;
  maxSessionEvents: number = 512;
  maxDirectoryMb: number = 200;
  maxRetainedRuns: number = 3;

  static customerSupport(): DiagnosticOptions {
    const options = new DiagnosticOptions();
    options.enabled = true;
    options.mode = DiagnosticMode.CUSTOMER_SUPPORT;
    return options;
  }

  static failureOnly(): DiagnosticOptions {
    const options = new DiagnosticOptions();
    options.enabled = true;
    options.mode = DiagnosticMode.FAILURE_ONLY;
    return options;
  }
}

export interface DiagnosticExportCallback {
  onSuccess(path: string): void;
  onError(errorCode: number, message: string): void;
}

export class DingqiaoErrorCode {
  static readonly CREATE_ENGINE_FAILED: number = 1002200001;
  static readonly START_LISTENING_FAILED: number = 1002200002;
  static readonly MAX_AUDIO_DURATION: number = 1002200003;
  static readonly FINISH_FAILED: number = 1002200004;
  static readonly CANCEL_FAILED: number = 1002200005;
  static readonly ENGINE_BUSY: number = 1002200006;
  static readonly ENGINE_NOT_INITIALIZED: number = 1002200007;
  static readonly ENGINE_DESTROYED: number = 1002200008;
  static readonly INTERNAL_ERROR: number = 1002200009;
  static readonly NOT_LISTENING: number = 1002200010;
  static readonly RECOGNITION_ERROR: number = 1002200011;
  static readonly NO_MIC_PERMISSION: number = 1002200012;
  static readonly VOICEPRINT_REGISTER_FAILED: number = 1002200020;
  static readonly VOICEPRINT_SAMPLE_COUNT: number = 1002200021;
  static readonly VOICEPRINT_SAMPLE_DURATION: number = 1002200022;
  static readonly VOICEPRINT_NOT_FOUND: number = 1002200024;
  static readonly LICENSE_FILE_UNREADABLE: number = 1002200030;
  static readonly LICENSE_INVALID: number = 1002200031;
  static readonly LICENSE_EXPIRED: number = 1002200032;
  static readonly LICENSE_DEVICE_MISMATCH: number = 1002200033;
  static readonly LICENSE_NOT_SET: number = 1002200034;
  static readonly LICENSE_ACTIVATION_FAILED: number = 1002200035;
}

export class DingqiaoEventCode {
  static readonly SPEECH_BEGIN: number = 1;
  static readonly SPEECH_END: number = 3;
  static readonly SPEAKER_VAD_CHANGED: number = 20;
  static readonly SPEAKER_VAD_DEBUG: number = 21;
  static readonly SPEAKER_VAD_REJECTED: number = 22;
}

export class DingqiaoOnlineMode {
  static readonly OFFLINE: number = 1;
}

export class DingqiaoRecognitionMode {
  static readonly RECORD: number = 0;
  static readonly STREAM: number = 1;
  /** @deprecated Use RECORD. */
  static readonly SINGLE: number = 0;
  /** @deprecated Use STREAM. */
  static readonly CONTINUOUS: number = 1;
}

export const DINGQIAO_AUDIO_FRAME_BYTES_20MS: number = 640;
export const DINGQIAO_AUDIO_FRAME_BYTES_40MS: number = 1280;
export const DINGQIAO_VOICEPRINT_MIN_SAMPLES: number = 1;
export const DINGQIAO_VOICEPRINT_MIN_SEC: number = 3;
export const DINGQIAO_VOICEPRINT_MAX_SEC: number = 60;
