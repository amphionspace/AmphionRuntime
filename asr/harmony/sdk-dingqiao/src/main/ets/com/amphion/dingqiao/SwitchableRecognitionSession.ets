import { AmphionRuntime, AsrCallback, AsrResult, AsrError, AsrErrorCode, AmphionMetrics, AsrTextNormalizationSpan, ResultAudioTimeline } from 'amphion_asr';

/** Structural contract shared by AsrSession and V95StreamingSession. */
export interface RecognitionSessionBackend {
  acceptPcmBytesAsync(audio: ArrayBuffer): Promise<void>;
  acceptPcmFloatAsync(samples: Float32Array): Promise<void>;
  requestStopFromCallback(): void;
  stopAsync(): Promise<void>;
  close(): void;
  start?(): void;
  closeAsync?(): Promise<void>;
}

export type RecognitionBackendFactory = (enabled: boolean, callback: AsrCallback) => RecognitionSessionBackend;

/** Explicit implementation required when passing callbacks across the HAR boundary. */
class SwitchableBackendCallback implements AsrCallback {
  onSessionStarted?: () => void;
  onSessionStopped?: () => void;
  onSpeechBegin?: () => void;
  onInitialSilenceTimeout?: () => void;
  onPartial?: (text: string) => void;
  onPartialResult?: (result: AsrResult) => void;
  onFinal?: (text: string, confidence: number) => void;
  onFinalResult?: (result: AsrResult) => void;
  onFinalRejected?: (result: AsrResult) => void;
  onEndpoint?: () => void;
  onDebug?: (message: string) => void;
  onMetrics?: (metrics: AmphionMetrics) => void;
  onError?: (error: AsrError) => void;
}

class BackendSegment {
  backend?: RecognitionSessionBackend;
  switching: boolean = false;
  retired: boolean = false;
  closing?: Promise<void>;
  offset: number;
  constructor(offset: number) { this.offset = offset; }
}

/** Internal adapter. start(), publish the parent session, then publish().
 * Every PCM write and switch occupies one ordered queue position. Factories must
 * return a fresh backend; V95 must retain its target condition for its lifetime.
 */
export class SwitchableRecognitionSession implements RecognitionSessionBackend {
  private factory: RecognitionBackendFactory;
  private callback: AsrCallback;
  private enabled: boolean;
  private requestedEnabled: boolean;
  private segment?: BackendSegment;
  private tail: Promise<void> = Promise.resolve();
  private finishPromise?: Promise<void>;
  private cleanup?: Promise<void>;
  private cleanupFailed: boolean = false;
  private lease = AmphionRuntime.retainSession();
  private started: boolean = false;
  private published: boolean = false;
  private startObserved: boolean = false;
  private startEmitted: boolean = false;
  private closed: boolean = false;
  private stopping: boolean = false;
  private completed: boolean = false;
  private lastSeen: boolean = false;
  private samplesFed: number = 0;
  private sampleRate: number;
  private callbackDepth: number = 0;

  private invoke(action: () => void): void {
    this.callbackDepth++;
    try { action(); } finally { this.callbackDepth--; }
  }

  constructor(enabled: boolean, callback: AsrCallback, factory: RecognitionBackendFactory, sampleRate: number = 16000) {
    if (!Number.isFinite(sampleRate) || sampleRate <= 0) {
      this.lease.release();
      throw new Error('Invalid session sample rate');
    }
    this.enabled = enabled;
    this.requestedEnabled = enabled;
    this.callback = callback;
    this.factory = factory;
    this.sampleRate = sampleRate;
  }

  start(): void {
    if (this.started || this.closed) throw new Error('Session is not new');
    this.started = true;
    try { this.open(this.enabled); }
    catch (error) {
      this.close();
      if (error instanceof Error) throw error;
      throw new Error(`${error}`);
    }
  }

  /** Call only after the parent has published this wrapper and configured it. */
  publish(): void {
    if (!this.started) throw new Error('Session has not started');
    this.published = true;
    this.emitStart();
  }

  private emitStart(): void {
    if (!this.published || !this.startObserved || this.startEmitted || this.closed) return;
    this.startEmitted = true;
    try { this.invoke((): void => { this.callback.onSessionStarted?.(); }); }
    catch (error) {
      this.close();
      if (error instanceof Error) throw error;
      throw new Error(`${error}`);
    }
  }

  private open(enabled: boolean): void {
    const segment = new BackendSegment(this.samplesFed / this.sampleRate);
    this.segment = segment;
    const active = (): boolean => !this.closed && !segment.retired;
    const result = (value: AsrResult): AsrResult => {
      // Snapshot before exposing: neither future switches nor backend reuse may
      // change a previously delivered final or its arrays.
      const copy = new AsrResult();
      copy.text = value.text;
      copy.rawText = value.rawText;
      if (value.textNormalization !== undefined) {
        copy.textNormalization = {
          text: value.textNormalization.text,
          spans: value.textNormalization.spans.map((span: AsrTextNormalizationSpan): AsrTextNormalizationSpan => ({
            sourceBegin: span.sourceBegin, sourceEnd: span.sourceEnd,
            textBegin: span.textBegin, textEnd: span.textEnd
          }))
        };
      }
      copy.confidence = value.confidence;
      copy.tokens = value.tokens.slice();
      copy.timestamps = value.timestamps.map((time: number): number => time + segment.offset);
      copy.tokenConfidences = value.tokenConfidences.slice();
      copy.speakerScore = value.speakerScore;
      copy.isTargetSpeaker = value.isTargetSpeaker;
      copy.isLast = value.isLast && !segment.switching;
      const endSample = ResultAudioTimeline.endSample(value);
      if (endSample !== undefined) {
        ResultAudioTimeline.record(copy, endSample + Math.round(segment.offset * this.sampleRate));
      }
      return copy;
    };
    const final = (value: AsrResult, rejected: boolean): void => {
      if (!active() || this.lastSeen) return;
      const copy = result(value);
      if (copy.isLast) this.lastSeen = true;
      this.invoke((): void => {
        if (rejected) this.callback.onFinalRejected?.(copy);
        else this.callback.onFinalResult?.(copy);
      });
    };
    const proxy = new SwitchableBackendCallback();
    proxy.onSessionStarted = (): void => {
      if (!active()) return;
      this.startObserved = true;
      // Synchronous constructor callbacks are held until backend assignment.
      if (segment.backend !== undefined) this.emitStart();
    };
    proxy.onSpeechBegin = (): void => { if (active()) this.invoke((): void => { this.callback.onSpeechBegin?.(); }); };
    proxy.onInitialSilenceTimeout = (): void => { if (active()) this.invoke((): void => { this.callback.onInitialSilenceTimeout?.(); }); };
    proxy.onPartial = (text: string): void => { if (active() && !this.lastSeen) this.invoke((): void => { this.callback.onPartial?.(text); }); };
    proxy.onPartialResult = (value: AsrResult): void => {
      if (active() && !this.lastSeen) this.invoke((): void => { this.callback.onPartialResult?.(result(value)); });
    };
    proxy.onFinal = (text: string, confidence: number): void => {
      if (active() && !this.lastSeen) this.invoke((): void => { this.callback.onFinal?.(text, confidence); });
    };
    proxy.onFinalResult = (value: AsrResult): void => final(value, false);
    proxy.onFinalRejected = (value: AsrResult): void => final(value, true);
    proxy.onEndpoint = (): void => { if (active()) this.invoke((): void => { this.callback.onEndpoint?.(); }); };
    proxy.onDebug = (message: string): void => { if (active()) this.invoke((): void => { this.callback.onDebug?.(message); }); };
    proxy.onMetrics = (metrics: AmphionMetrics): void => { if (active()) this.invoke((): void => { this.callback.onMetrics?.(metrics); }); };
    proxy.onError = (error: AsrError): void => {
      if (!active()) return;
      try { this.invoke((): void => { this.callback.onError?.(error); }); } finally { this.close(); }
    };
    proxy.onSessionStopped = (): void => {
      if (!active() || segment.switching || this.completed) return;
      this.completed = true;
      this.stopping = true;
      try { this.invoke((): void => { this.callback.onSessionStopped?.(); }); }
      finally { if (this.finishPromise === undefined) this.scheduleCleanup(); }
    };
    segment.backend = this.factory(enabled, proxy);
    if (this.closed) { segment.backend.close(); return; }
    segment.backend.start?.();
    this.emitStart();
  }

  acceptPcmBytesAsync(audio: ArrayBuffer): Promise<void> {
    if (this.closed || this.stopping) return Promise.resolve();
    if (audio.byteLength % 2 !== 0) return Promise.reject(new Error('PCM16 byte length must be even'));
    const copy = audio.slice(0);
    return this.write(copy.byteLength / 2, async (backend: RecognitionSessionBackend): Promise<void> => {
      await backend.acceptPcmBytesAsync(copy);
    });
  }

  acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    if (this.closed || this.stopping) return Promise.resolve();
    // ArkTypedArray slice may copy beyond a view into its remaining backing
    // storage. Allocate exactly the visible PCM, including for tiny subarrays.
    const copy = new Float32Array(samples.length);
    for (let index = 0; index < samples.length; index++) {
      const sample = samples[index];
      if (!Number.isFinite(sample)) return Promise.reject(new Error('PCM contains non-finite samples'));
      copy[index] = sample;
    }
    return this.write(copy.length, async (backend: RecognitionSessionBackend): Promise<void> => {
      await backend.acceptPcmFloatAsync(copy);
    });
  }

  private write(count: number, feed: (backend: RecognitionSessionBackend) => Promise<void>): Promise<void> {
    if (!this.started) return Promise.reject(new Error('Session has not started'));
    return this.enqueue(async (): Promise<void> => {
      const backend = this.segment?.backend;
      if (this.closed || this.completed || backend === undefined) return;
      await feed(backend);
      this.samplesFed += count;
    });
  }

  setSpeakerVadEnabled(enabled: boolean): void {
    if (this.closed || this.stopping || enabled === this.requestedEnabled) return;
    this.requestedEnabled = enabled;
    void this.enqueue(async (): Promise<void> => {
      if (this.closed || this.completed || enabled === this.enabled) return;
      const old = this.segment;
      if (old !== undefined) {
        old.switching = true;
        await old.backend?.stopAsync();
        await this.retire(old);
      }
      if (this.closed) return;
      this.enabled = enabled;
      this.open(enabled);
    });
  }

  // The parent dispatcher calls stopAsync after its already accepted PCM drains.
  // Only callback reentry is forwarded; external intent must not stop that PCM.
  requestStopFromCallback(): void {
    if (this.callbackDepth > 0 && !this.closed) {
      this.segment?.backend?.requestStopFromCallback();
    }
  }

  stopAsync(): Promise<void> {
    if (this.finishPromise !== undefined) return this.finishPromise;
    this.stopping = true;
    this.finishPromise = this.enqueue(async (): Promise<void> => {
      if (!this.closed && !this.completed) await this.segment?.backend?.stopAsync();
      if (this.segment !== undefined) await this.retire(this.segment);
      this.lease.release();
    });
    return this.finishPromise;
  }

  close(): void {
    if (this.cleanupFailed) {
      this.cleanupFailed = false;
      if (this.segment !== undefined) this.segment.closing = undefined;
    }
    const wasClosed = this.closed;
    this.closed = true; // Immediate cancel barrier, including callback reentry.
    if (!wasClosed && this.segment?.retired !== true) this.segment?.backend?.close();
    this.scheduleCleanup();
  }

  async closeAsync(): Promise<void> {
    this.close();
    await this.cleanup;
  }

  private retire(segment: BackendSegment): Promise<void> {
    if (segment.closing !== undefined) return segment.closing;
    segment.retired = true;
    segment.closing = this.closeBackend(segment.backend);
    return segment.closing;
  }

  private async closeBackend(backend: RecognitionSessionBackend | undefined): Promise<void> {
    if (backend === undefined) return;
    backend.close();
    await backend.closeAsync?.();
  }

  private scheduleCleanup(): void {
    if (this.cleanup !== undefined) return;
    this.cleanup = this.tail.catch((): void => {}).then(async (): Promise<void> => {
      if (this.segment !== undefined) await this.retire(this.segment);
      this.lease.release();
    });
    // Keep the lease on failed close; an explicit closeAsync observes failure.
    void this.cleanup.catch((error: Object): void => {
      this.cleanup = undefined;
      this.cleanupFailed = true;
      this.lease.recordCloseFailure((): Promise<void> => this.closeAsync(),
        new Error(`Recognition backend cleanup failed: ${error}`));
    });
  }

  private enqueue(action: () => Promise<void>): Promise<void> {
    const work = this.tail.then(action);
    this.tail = work;
    void work.catch((error: Error): void => {
      if (this.closed) return;
      try { this.invoke((): void => { this.callback.onError?.(new AsrError(AsrErrorCode.DECODE_FAILED, `${error}`)); }); }
      finally { this.close(); }
    });
    return work;
  }
}
