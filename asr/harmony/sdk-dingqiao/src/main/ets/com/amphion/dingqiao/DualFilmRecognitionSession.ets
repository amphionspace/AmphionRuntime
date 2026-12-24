import { AmphionRuntime, AsrCallback, AsrResult, AsrError, AsrErrorCode,
  AmphionMetrics, V95StreamingSession, V95StreamingSessionOptions, ResultAudioTimeline } from 'amphion_asr';
import { RecognitionSessionBackend } from './SwitchableRecognitionSession';

class DualFilmCallback implements AsrCallback {
  onSessionStarted?: () => void;
  onSessionStopped?: () => void;
  onSpeechBegin?: () => void;
  onInitialSilenceTimeout?: () => void;
  onPartialResult?: (result: AsrResult) => void;
  onFinalResult?: (result: AsrResult) => void;
  onFinalRejected?: (result: AsrResult) => void;
  onEndpoint?: () => void;
  onMetrics?: (metrics: AmphionMetrics) => void;
  onError?: (error: AsrError) => void;
}

/** Unconditioned V155 is speculative only; every public final comes from FiLM ASR. */
export class DualFilmRecognitionSession implements RecognitionSessionBackend {
  private target?: V95StreamingSession;
  private readonly callback: AsrCallback;
  private readonly lease = AmphionRuntime.retainSession();
  private targetTail: Promise<void> = Promise.resolve();
  private finishPromise?: Promise<void>;
  private cleanup?: Promise<void>;
  private started: boolean = false;
  private closed: boolean = false;
  private stopping: boolean = false;
  private completed: boolean = false;
  private lastSeen: boolean = false;
  private accepted: number = 0;
  private targetAccepted: number = 0;
  private committed: number = 0;
  private callbackDepth: number = 0;

  constructor(options: V95StreamingSessionOptions, callback: AsrCallback) {
    this.callback = callback;
    const authoritative = new DualFilmCallback();
    authoritative.onSessionStarted = (): void => {
      this.invoke((): void => { callback.onSessionStarted?.(); });
    };
    authoritative.onSpeechBegin = (): void => { this.invoke((): void => { callback.onSpeechBegin?.(); }); };
    authoritative.onInitialSilenceTimeout = (): void => { this.invoke((): void => { callback.onInitialSilenceTimeout?.(); }); };
    authoritative.onEndpoint = (): void => { this.invoke((): void => { callback.onEndpoint?.(); }); };
    authoritative.onMetrics = (m: AmphionMetrics): void => { this.invoke((): void => { callback.onMetrics?.(m); }); };
    authoritative.onFinalResult = (r: AsrResult): void => { this.deliverFinal(r, false); };
    authoritative.onFinalRejected = (r: AsrResult): void => { this.deliverFinal(r, true); };
    authoritative.onSessionStopped = (): void => {
      this.stopping = true;
      this.notifyStopped();
      void this.closeAsync();
    };
    authoritative.onError = (e: AsrError): void => { this.fail(e); };
    authoritative.onPartialResult = (r: AsrResult): void => {
      if (this.lastSeen) return;
      this.invoke((): void => { callback.onPartial?.(r.text); });
      this.invoke((): void => { callback.onPartialResult?.(r); });
    };
    try {
      this.target = new V95StreamingSession(options, authoritative);
    } catch (error) {
      this.closed = true;
      this.target?.close();
      const target = this.target;
      if (target === undefined) this.lease.release();
      else void target.closeAsync().then((): void => { this.lease.release(); },
        (): void => { this.lease.release(); });
      throw new Error(`${error}`);
    }
  }

  private invoke(action: () => void): void {
    if (this.closed) return;
    this.callbackDepth++;
    try { action(); } finally { this.callbackDepth--; }
  }

  start(): void {
    if (this.started || this.closed) return;
    this.started = true;
    this.target?.start();
  }

  private deliverFinal(result: AsrResult, rejected: boolean): void {
    if (this.closed || this.lastSeen) return;
    const end = ResultAudioTimeline.endSample(result);
    if (end === undefined || end < this.committed || end > this.accepted) {
      this.fail(new Error('Target final omitted valid original PCM boundary')); return;
    }
    this.committed = end;
    this.lastSeen = result.isLast;
    if (this.lastSeen) this.stopping = true;
    if (rejected) this.invoke((): void => { this.callback.onFinalRejected?.(result); });
    else {
      const corrected = new AsrResult(); corrected.text = result.text;
      corrected.rawText = result.rawText; corrected.isLast = false;
      this.invoke((): void => { this.callback.onPartial?.(result.text); });
      this.invoke((): void => { this.callback.onPartialResult?.(corrected); });
      this.invoke((): void => { this.callback.onFinal?.(result.text, result.confidence); });
      this.invoke((): void => { this.callback.onFinalResult?.(result); });
    }
  }

  async acceptPcmBytesAsync(bytes: ArrayBuffer): Promise<void> {
    if (bytes.byteLength % 2 !== 0) throw new Error('PCM16 byte length must be even');
    const view = new DataView(bytes); const wave = new Float32Array(bytes.byteLength / 2);
    for (let i = 0; i < wave.length; i++) wave[i] = view.getInt16(i * 2, true) / 32768;
    await this.acceptPcmFloatAsync(wave);
  }

  acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    if (this.closed || this.stopping || samples.length === 0) return Promise.resolve();
    const wave = new Float32Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      if (!Number.isFinite(samples[i])) return Promise.reject(new Error('Non-finite PCM'));
      wave[i] = samples[i];
    }
    if (this.accepted - this.targetAccepted + wave.length > 16000 * 60) return Promise.reject(new Error('Target ASR backlog exceeded 60s'));
    this.accepted += wave.length;
    const targetWork = this.targetTail.then(async (): Promise<void> => {
      if (this.closed) return;
      await this.target?.acceptPcmFloatAsync(wave);
      this.targetAccepted += wave.length;
    });
    this.targetTail = targetWork;
    void targetWork.catch((error: Error): void => { this.fail(error); });
    return Promise.resolve();
  }

  requestStopFromCallback(): void {
    if (this.callbackDepth > 0) this.target?.requestStopFromCallback();
  }

  private notifyStopped(): void {
    if (this.closed || this.completed) return;
    this.completed = true;
    this.invoke((): void => { this.callback.onSessionStopped?.(); });
  }

  stopAsync(): Promise<void> {
    if (this.finishPromise !== undefined) return this.finishPromise;
    this.stopping = true;
    this.finishPromise = (async (): Promise<void> => {
      await this.targetTail;
      if (!this.closed) await this.target?.stopAsync();
      this.notifyStopped();
      await this.closeAsync();
    })();
    return this.finishPromise;
  }

  close(): void {
    this.closed = true; this.target?.close();
    void this.closeAsync();
  }

  closeAsync(): Promise<void> {
    if (this.cleanup !== undefined) return this.cleanup;
    this.closed = true; this.target?.close();
    this.cleanup = (async (): Promise<void> => {
      await this.targetTail.catch((): void => {});
      await this.target?.closeAsync();
      this.lease.release();
    })();
    return this.cleanup;
  }

  private fail(error: Error | AsrError): void {
    if (this.closed) return;
    try {
      this.invoke((): void => { this.callback.onError?.(error instanceof AsrError ? error :
        new AsrError(AsrErrorCode.DECODE_FAILED, `${error}`)); });
    } finally { this.close(); }
  }
}
