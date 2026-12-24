import native, { ProfileResult, Endpoint, ScoreBoundary } from 'libv139.so';
import { AmphionRuntime } from './Runtime';
import { AuxiliaryRuntimeModel } from './AuxiliaryRuntimeModels';
import { RuntimeSessionLease } from './RuntimeReleaseGate';
import { AsrCallback, AsrError, AsrErrorCode, AsrResult } from './Types';
import { InitialSilenceTracker } from './InitialSilenceTracker';
import { ResultAudioTimeline } from './ResultAudioTimeline';
import { renderV95Text } from './V95TextRenderer';
import { AssetRegistry } from './AssetRegistry';
import { Vad as SherpaVad } from 'sherpa_onnx';
import { Logger } from './RuntimeSupport';

export interface V95ModelPreloadOptions {
  modelDirectory: string;
  threads?: number;
  prepare?: () => Promise<void>;
}

export interface V95StreamingSessionOptions {
  /** Dual-recognizer mode does not publish/commit speculative target prefixes. */
  earlyPartialSnapshots?: boolean;
  targetEndpoints?: boolean;
  sharedPreview?: boolean;
  modelDirectory: string;
  registration: Float32Array;
  enrollmentCache?: ArrayBuffer;
  persistEnrollment?: (data: ArrayBuffer) => void;
  threads?: number;
  hotwords?: string[];
  hotwordsScore?: number;
  hotwordVocabPath?: string;
  initialSilenceTimeoutMs?: number;
  context?: Context;
  /** Stateful real speech classifier. Receives exactly 512 original PCM samples per call. */
  speechDetector?: (frame512: Float32Array) => boolean;
  maxUtteranceSamples?: number;
  prepare?: () => Promise<void>;
  endpointSilenceMs?: number;
  scoreThreshold?: number;
  verify?: boolean;
  speakerVadEnabled?: boolean;
  score?: (samples: Float32Array) => Promise<number | undefined>;
  normalize?: (result: AsrResult) => void;
}

interface PreparedSpeakerScore { value?: number; error?: Error; }

// Native emission times are seconds on the caller's original PCM timeline.
function checked(reply: ProfileResult): ProfileResult {
  if (reply.status !== 'OK') throw new Error(reply.error);
  return reply;
}

function copyPcm(pcm: Float32Array): Float32Array {
  const copy = new Float32Array(pcm.length);
  for (let i = 0; i < pcm.length; i++) {
    if (!Number.isFinite(pcm[i])) throw new Error('PCM contains non-finite samples');
    copy[i] = pcm[i];
  }
  return copy;
}

/** Serializes the process singleton, including load/open/unload, across sessions. */
class V95ModelRegistry {
  private static tail: Promise<void> = Promise.resolve();
  private static directory: string = '';
  private static threads: number = 0;
  private static references: number = 0;
  private static loaded: boolean = false;
  private static loading: boolean = false;
  private static queuedSessions: number = 0;
  private static registered: boolean = false;
  private static closing: boolean = false;
  private static unloadPromise?: Promise<void>;
  private static unloadResolve?: () => void;
  private static unloadReject?: (error: Error) => void;
  static backend = native;

  static register(): void {
    if (V95ModelRegistry.registered) return;
    AmphionRuntime.registerAuxiliaryModel(new V95AuxiliaryRuntimeModel());
    V95ModelRegistry.registered = true;
  }

  static sessionQueued(): void { V95ModelRegistry.queuedSessions++; }
  static sessionDequeued(): void { V95ModelRegistry.queuedSessions--; }

  static checkAdmission(): void {
    if (V95ModelRegistry.closing) throw new Error('V95 model unload is pending');
  }

  static isPrepared(directory: string, threads: number): boolean {
    return V95ModelRegistry.loaded && !V95ModelRegistry.closing &&
      V95ModelRegistry.directory === directory && V95ModelRegistry.threads === threads;
  }

  static isLoaded(): boolean {
    // Include prepared/queued cold sessions so Runtime release cannot miss a
    // load that has a lease but has not yet entered the native serial lane.
    return V95ModelRegistry.loaded || V95ModelRegistry.loading || V95ModelRegistry.queuedSessions > 0;
  }

  static activeStreamCount(): number {
    // Includes retained sessions whose native open is pending, and stays
    // nonzero until native close returns and the session drops its reference.
    return V95ModelRegistry.references;
  }

  static run<T>(action: () => Promise<T>): Promise<T> {
    const work = V95ModelRegistry.tail.then(action);
    V95ModelRegistry.tail = work.then((): void => {}, (): void => {});
    return work;
  }

  static async retain(directory: string, threads: number): Promise<void> {
    // Only sessions admitted before unload reach this lane. Their Runtime lease
    // already owns the right to finish preparation, open, feed and drain.
    if (V95ModelRegistry.loaded &&
      (directory !== V95ModelRegistry.directory || threads !== V95ModelRegistry.threads)) {
      if (V95ModelRegistry.references > 0) throw new Error('V95 model busy with different configuration');
      checked(await V95ModelRegistry.backend.unload());
      V95ModelRegistry.loaded = false;
    }
    if (!V95ModelRegistry.loaded) {
      V95ModelRegistry.loading = true;
      try { checked(await V95ModelRegistry.backend.load(directory, threads)); }
      finally { V95ModelRegistry.loading = false; }
      V95ModelRegistry.loaded = true;
      V95ModelRegistry.directory = directory;
      V95ModelRegistry.threads = threads;
    }
    V95ModelRegistry.references++;
  }

  static async release(): Promise<void> {
    if (V95ModelRegistry.references > 0) V95ModelRegistry.references--;
    if (V95ModelRegistry.references === 0 && V95ModelRegistry.queuedSessions === 0 && V95ModelRegistry.closing) {
      await V95ModelRegistry.finishUnload();
    }
  }

  static requestUnload(): Promise<void> {
    if (V95ModelRegistry.unloadPromise !== undefined) return V95ModelRegistry.unloadPromise;
    V95ModelRegistry.closing = true;
    const pending = new Promise<void>((resolve: () => void, reject: (error: Error) => void): void => {
      V95ModelRegistry.unloadResolve = resolve;
      V95ModelRegistry.unloadReject = reject;
    });
    V95ModelRegistry.unloadPromise = pending;
    // Never await references reaching zero inside this lane: session cleanup
    // needs the same lane to close its stream and drop the last reference.
    V95ModelRegistry.run(async (): Promise<void> => {
      if (V95ModelRegistry.closing && V95ModelRegistry.references === 0 &&
        V95ModelRegistry.queuedSessions === 0) await V95ModelRegistry.finishUnload();
    }).catch((): void => {}); // The explicit unload promise exposes failure.
    return pending;
  }

  private static async finishUnload(): Promise<void> {
    try {
      if (V95ModelRegistry.loaded) checked(await V95ModelRegistry.backend.unload());
      V95ModelRegistry.loaded = false;
      V95ModelRegistry.closing = false;
      const resolve = V95ModelRegistry.unloadResolve;
      V95ModelRegistry.unloadPromise = undefined;
      V95ModelRegistry.unloadResolve = undefined;
      V95ModelRegistry.unloadReject = undefined;
      resolve?.();
    } catch (error) {
      const failure = error instanceof Error ? error : new Error(`${error}`);
      const reject = V95ModelRegistry.unloadReject;
      V95ModelRegistry.unloadPromise = undefined;
      V95ModelRegistry.unloadResolve = undefined;
      V95ModelRegistry.unloadReject = undefined;
      // Keep loaded/closing and all cleanup leases intact for an explicit retry.
      reject?.(failure);
      throw failure;
    }
  }
}

/** All libv139 asynchronous work shares one native busy flag, including the
 * independent Sortformer stream. Keep unload/load in that same ordered lane. */
export function runV95NativeOperation<T>(action: () => Promise<T>): Promise<T> {
  return V95ModelRegistry.run(action);
}

class V95AuxiliaryRuntimeModel implements AuxiliaryRuntimeModel {
  isLoaded(): boolean { return V95ModelRegistry.isLoaded(); }
  activeStreamCount(): number { return V95ModelRegistry.activeStreamCount(); }
  unload(): Promise<void> { return V95ModelRegistry.requestUnload(); }
}

/** Real incremental PCM adapter. Construction never invokes public callbacks. */
export class V95StreamingSession {
  /** Prepare shared weights without opening a stream or requiring an enrollment. */
  static async preload(options: V95ModelPreloadOptions, pcm?: Float32Array, cache?: ArrayBuffer, save?: (data: ArrayBuffer) => void): Promise<void> {
    const directory = options.modelDirectory;
    const threads = options.threads ?? 4;
    if (!directory || !Number.isInteger(threads) || threads < 1 || threads > 8) {
      throw new Error('Invalid V95 preload options');
    }
    V95ModelRegistry.register();
    V95ModelRegistry.checkAdmission();
    const lease = AmphionRuntime.retainSession();
    V95ModelRegistry.sessionQueued();
    try {
      await V95ModelRegistry.run(async (): Promise<void> => {
        let retained = false;
        try {
          if (!V95ModelRegistry.isPrepared(directory, threads)) await options.prepare?.();
          await V95ModelRegistry.retain(directory, threads);
          retained = true;
          if (pcm !== undefined && save !== undefined) {
            const result = checked(await V95ModelRegistry.backend.open(pcm, 600, 320000, [], 1, '', false, false, true, cache));
            try {
              if (result.cacheHit !== 1) {
                if (result.enrollmentCache === undefined) throw new Error('Missing V155 enrollment features');
                save(result.enrollmentCache);
              }
              console.info(`[V155Cache] prepare hit=${result.cacheHit} nativeMs=${result.totalMs}`);
            } finally { checked(await V95ModelRegistry.backend.closeStream(result.streamId)); }
          }
        } finally {
          V95ModelRegistry.sessionDequeued();
          if (retained) await V95ModelRegistry.release();
        }
      });
    } finally { lease.release(); }
  }

  static isModelPrepared(modelDirectory: string, threads: number = 4): boolean {
    return V95ModelRegistry.isPrepared(modelDirectory, threads);
  }

  readonly readyPromise: Promise<void>;
  private options: V95StreamingSessionOptions;
  private callback: AsrCallback;
  private lease: RuntimeSessionLease;
  private tail: Promise<void> = Promise.resolve();
  private streamId?: number;
  private retained: boolean = false;
  private started: boolean = false;
  private closed: boolean = false;
  private stopping: boolean = false;
  private quiescent: boolean = false;
  private cleanup?: Promise<void>;
  private finishPromise?: Promise<void>;
  private pcm: Float32Array[] = [];
  private pcmStart: number = 0;
  private samplesAccepted: number = 0;
  private processedSamples: number = 0;
  private committedTokens: number = 0;
  private nativeCommittedTokens: number = 0;
  private finishIntent: boolean = false;
  private pendingFinal?: AsrResult;
  private speechActive: boolean = false;
  private timeoutSamples: number;
  private lastPartial: string = '';
  private stablePartialTokens: string[] = [];
  private silence: InitialSilenceTracker;
  private capacity: number;
  private initialVad?: SherpaVad;
  private initialVadKey: string = '';
  private initialVadCarry: Float32Array = new Float32Array(0);
  private callbackDepth: number = 0;
  private deliveryTail: Promise<void> = Promise.resolve();
  private scoreTail: Promise<void> = Promise.resolve();
  private preparedScores: Map<string, Promise<PreparedSpeakerScore>> = new Map();
  private scorePollTimer: number = -1;

  constructor(options: V95StreamingSessionOptions, callback: AsrCallback) {
    const threads = options.threads ?? 4;
    const timeout = options.initialSilenceTimeoutMs ?? 0;
    this.timeoutSamples = Math.round(timeout * 16);
    const maxUtteranceSamples = options.maxUtteranceSamples ?? 320000;
    // The native cap is on the acoustic timeline. Its endpoint becomes public
    // only after Sortformer/encoder lookahead, so retain that real PCM as well.
    this.capacity = Math.max(1920000, maxUtteranceSamples + 160000);
    if (!options.modelDirectory || !Number.isInteger(threads) || threads < 1 || threads > 8 ||
      !Number.isFinite(timeout) || timeout < 0 || !Number.isInteger(maxUtteranceSamples) || maxUtteranceSamples < 160 ||
      options.registration.length === 0) throw new Error('Invalid V95 session options');
    if (timeout > 0 && options.context === undefined && options.speechDetector === undefined) {
      throw new Error('vadBegin requires context for Silero VAD or a real speechDetector');
    }
    if (options.speakerVadEnabled === false) throw new Error('V95 requires target-speaker ASR; disable requires baseline ASR routing');
    const endpointSilenceMs = options.endpointSilenceMs ?? 800;
    const scoreThreshold = options.scoreThreshold ?? 0.35;
    if (!Number.isFinite(endpointSilenceMs) ||
      (endpointSilenceMs !== 0 && (endpointSilenceMs < 500 || endpointSilenceMs > 10000)) ||
      !Number.isFinite(scoreThreshold) || scoreThreshold < -1 || scoreThreshold > 1) {
      throw new Error('Invalid V95 endpoint silence or score threshold');
    }
    const registration = copyPcm(options.registration);
    const hotwords = options.hotwords?.slice() ?? [];
    const hotwordsScore = options.hotwordsScore ?? 1.0;
    const hotwordVocabPath = options.hotwordVocabPath ?? `${options.modelDirectory}/bbpe.vocab`;
    if (!Number.isFinite(hotwordsScore) || hotwordsScore < 0 || hotwordsScore > 5) {
      throw new Error('hotwordsScore must be in [0.0, 5.0]');
    }
    this.options = options;
    this.callback = callback;
    this.silence = new InitialSilenceTracker(timeout, 16000);
    V95ModelRegistry.register();
    V95ModelRegistry.checkAdmission();
    this.lease = AmphionRuntime.retainSession();
    V95ModelRegistry.sessionQueued();
    this.readyPromise = V95ModelRegistry.run(async (): Promise<void> => {
      try {
        if (this.closed) return;
        await options.prepare?.();
        if (this.closed) return;
        if (timeout > 0 && options.speechDetector === undefined && options.context !== undefined) {
          const model = `${AssetRegistry.ROOT}/vad/v1/silero_vad.onnx`;
          this.initialVadKey = AmphionRuntime.vadKeyFor(model, 0.5, 0.25, 0.25, 15);
          this.initialVad = AmphionRuntime.acquireVad(options.context, model, 0.5, 0.25, 0.25, 15);
          this.initialVad.reset();
        }
        await V95ModelRegistry.retain(options.modelDirectory, threads);
        this.retained = true;
        if (this.closed) return;
        const reply = checked(await V95ModelRegistry.backend.open(registration, endpointSilenceMs,
          maxUtteranceSamples, hotwords, hotwordsScore, hotwordVocabPath, this.options.score !== undefined, this.options.earlyPartialSnapshots ?? true, this.options.targetEndpoints ?? false, options.enrollmentCache, this.options.sharedPreview ?? false));
        if (reply.streamId === undefined) throw new Error('Native open omitted streamId');
        this.streamId = reply.streamId;
        console.info(`[V155Cache] open hit=${reply.cacheHit} nativeMs=${reply.totalMs}`);
        if (reply.enrollmentCache !== undefined && options.persistEnrollment !== undefined) {
          try { options.persistEnrollment(reply.enrollmentCache); } catch (_) { Logger.w('V155 cache write failed'); }
        }
        {
          this.scorePollTimer = setInterval((): void => {
            if (this.closed) return;
            try { this.pollScoreBoundaries(); this.pollPartials(); } catch (error) { this.fail(new Error(`${error}`)); }
          }, 20);
        }
        if (reply.hotwordUnknownRows > 0) {
          Logger.w(`V95 hotwordUnknownRows=${reply.hotwordUnknownRows}; matching for these rows is not guaranteed`);
        }
      } finally { V95ModelRegistry.sessionDequeued(); }
    });
    this.tail = this.readyPromise;
    // Attach immediately so cold-load failure cannot become an unhandled rejection.
    this.readyPromise.catch((error: Error): void => { this.fail(error); });
  }

  /** Optional preload; caller must still publish the returned session before start(). */
  static async create(options: V95StreamingSessionOptions, callback: AsrCallback): Promise<V95StreamingSession> {
    const session = new V95StreamingSession(options, callback);
    await session.readyPromise;
    return session;
  }

  start(): void {
    if (this.started || this.closed) throw new Error('V95 session is not new');
    this.started = true;
    try { this.invoke((): void => { this.callback.onSessionStarted?.(); }); }
    catch (error) {
      this.close();
      if (error instanceof Error) throw error;
      throw new Error(`${error}`);
    }
  }

  isClosed(): boolean { return this.closed; }
  isQuiescent(): boolean { return this.quiescent; }

  acceptPcmBytesAsync(bytes: ArrayBuffer): Promise<void> {
    if (bytes.byteLength % 2 !== 0) return Promise.reject(new Error('PCM16 byte length must be even'));
    const view = new DataView(bytes);
    const pcm = new Float32Array(bytes.byteLength / 2);
    for (let i = 0; i < pcm.length; i++) pcm[i] = view.getInt16(i * 2, true) / 32768;
    return this.acceptPcmFloatAsync(pcm);
  }

  acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    if (this.closed || this.stopping) return Promise.resolve();
    if (!this.started) return Promise.reject(new Error('V95 session has not started'));
    const copy = copyPcm(samples);
    return this.enqueue(async (): Promise<void> => {
      if (this.silence.hasTimedOut()) return;
      // Bound ingress chunks without replaying any sample. Native owns its lookahead.
      for (let offset = 0; offset < copy.length && !this.closed;) {
        const remaining = copy.length - offset;
        const count = this.silence.isArmed() ?
          Math.min(remaining, 320, this.timeoutSamples - this.samplesAccepted) : Math.min(remaining, 1600);
        if (count <= 0) throw new Error('Invalid initial-silence input boundary');
        const part = copyPcm(copy.subarray(offset, offset + count));
        if (this.samplesAccepted - this.pcmStart + part.length > this.capacity) {
          // Preserve bounded PCM ownership without turning a slow score into
          // a new overflow/error for otherwise valid ordered audio.
          await this.deliveryTail;
          if (this.closed) break;
        }
        if (this.samplesAccepted - this.pcmStart + part.length > this.capacity) {
          throw new Error('V95 utterance PCM capacity exceeded before endpoint');
        }
        this.pcm.push(part);
        this.samplesAccepted += part.length;
        this.observeInitialSpeech(part);
        if (this.closed) break;
        await this.acceptNative(part, false);
        if (this.silence.isArmed() && this.samplesAccepted >= this.timeoutSamples && this.silence.confirmTimeout()) {
          this.invoke((): void => { this.callback.onInitialSilenceTimeout?.(); });
          if (!this.closed) this.stopAsync().catch((): void => {});
        }
        offset += count;
        if (this.silence.hasTimedOut()) break;
      }
    });
  }

  requestStopFromCallback(): void {
    if (this.callbackDepth > 0) this.finishIntent = true;
  }

  setSpeakerVadEnabled(enabled: boolean): void {
    if (!enabled) throw new Error('V95 cannot disable target-speaker ASR; switch to baseline ASR');
  }

  stopAsync(): Promise<void> {
    if (this.finishPromise !== undefined) return this.finishPromise;
    if (this.closed) return Promise.resolve();
    this.finishIntent = true;
    this.stopping = true;
    this.finishPromise = this.enqueue(async (): Promise<void> => {
      await this.acceptNative(new Float32Array(0), true);
      if (this.closed) return;
      this.closed = true;
      try { this.invoke((): void => { this.callback.onSessionStopped?.(); }); }
      finally { this.scheduleCleanup(); }
    });
    return this.finishPromise;
  }

  close(): void {
    this.closed = true; // Synchronous cancel barrier, even across an awaited native/score call.
    this.scheduleCleanup();
  }

  /** Drain native close and any pending explicit model unload; idle L2 weights stay resident. */
  async closeAsync(): Promise<void> {
    this.close();
    await this.cleanup;
  }

  private enqueue(action: () => Promise<void>): Promise<void> {
    const work = this.tail.then(async (): Promise<void> => {
      if (!this.closed) await action();
    });
    this.tail = work;
    work.catch((error: Error): void => { this.fail(error); });
    return work;
  }

  private async acceptNative(pcm: Float32Array, final: boolean): Promise<void> {
    const reply = await V95ModelRegistry.run(async (): Promise<ProfileResult | undefined> => {
      if (this.closed) return undefined;
      if (this.streamId === undefined) throw new Error('V95 stream is not ready');
      return checked(await V95ModelRegistry.backend.accept(this.streamId, pcm, final));
    });
    if (this.closed || reply === undefined) return;
    this.pollScoreBoundaries();
    this.pollPartials();
    // Apply input-clock speech evidence before returning admission to the PCM
    // dispatcher. User-visible results belong to the separate ordered lane.
    this.observeNativeSpeech(reply);
    const delivery = this.deliveryTail.then(async (): Promise<void> => {
      if (!this.closed) await this.deliverNative(reply, final);
    });
    this.deliveryTail = delivery;
    delivery.catch((error: Error): void => { this.fail(error); });
    if (final) await delivery;
  }

  private pollPartials(): void {
    if (this.closed || this.streamId === undefined) return;
    const snapshots = V95ModelRegistry.backend.pollPartials(this.streamId);
    for (const snapshot of snapshots) {
      if (!Number.isInteger(snapshot.pendingTokenStart) || snapshot.pendingTokenStart < 0 ||
        !Number.isInteger(snapshot.acceptedSamples) || snapshot.acceptedSamples > this.samplesAccepted ||
        snapshot.acceptedSamples < 0 || snapshot.tokenTexts.length !== snapshot.timestamps.length ||
        !Number.isInteger(snapshot.stableTokenCount) || snapshot.stableTokenCount < 0 ||
        snapshot.stableTokenCount > snapshot.tokenTexts.length) throw new Error('Invalid native partial snapshot');
      for (const timestamp of snapshot.timestamps) {
        if (!Number.isFinite(timestamp) || timestamp < 0 || timestamp * 16000 > snapshot.acceptedSamples) {
          throw new Error('Invalid native partial timestamp');
        }
        if (this.timeoutSamples === 0 || timestamp * 16000 <= this.timeoutSamples) this.silence.markSpeechDetected();
      }
      // Immutable native snapshots enter the same ordered delivery lane as
      // endpoint results. A snapshot never freezes a public utterance.
      const delivery = this.deliveryTail.then((): void => {
        if (this.closed || this.silence.hasTimedOut()) return;
        if (snapshot.pendingTokenStart !== this.committedTokens) throw new Error('Partial belongs to a different utterance');
        for (let i = 0; i < this.stablePartialTokens.length; i++) {
          if (snapshot.tokenTexts[i] !== this.stablePartialTokens[i]) throw new Error('Native stable prefix changed');
        }
        if (snapshot.stableTokenCount < this.stablePartialTokens.length) throw new Error('Native stable prefix shrank');
        this.stablePartialTokens = snapshot.tokenTexts.slice(0, snapshot.stableTokenCount);
        this.deliverPartial(snapshot.pendingText, snapshot.tokenTexts, snapshot.timestamps);
      });
      this.deliveryTail = delivery;
      delivery.catch((error: Error): void => { this.fail(error); });
    }
  }

  private deliverPartial(pendingText: string, tokens: string[], timestamps: number[]): void {
    const text = renderV95Text(pendingText);
    if (text.length === 0 || text === this.lastPartial) return;
    this.lastPartial = text;
    const partial = this.makeResult(text, tokens, timestamps, false);
    this.invoke((): void => { this.callback.onPartial?.(partial.text); });
    if (!this.closed) this.invoke((): void => { this.callback.onPartialResult?.(partial); });
  }

  private observeNativeSpeech(result: ProfileResult): void {
    if (!this.silence.hasTimedOut()) {
      for (const timestamp of result.timestamps) {
        if (this.timeoutSamples === 0 || timestamp * 16000 <= this.timeoutSamples) {
          this.silence.markSpeechDetected();
          break;
        }
      }
    }
  }

  private async deliverNative(result: ProfileResult, final: boolean): Promise<void> {
    const through = result.speechObservedThroughSample;
    if (!Number.isInteger(through) || through < this.processedSamples || through > this.samplesAccepted) {
      throw new Error('Invalid native speechObservedThroughSample');
    }
    // Sortformer activity remains endpoint evidence. The independent Silero
    // clock owns vadBegin, so its 2.64s lookahead cannot delay that deadline.
    for (const activity of result.activity) {
      const frameEnd = Math.min(through, Math.round((activity.time + 0.01) * 16000));
      if (frameEnd <= this.processedSamples) continue;
      const speech = Math.max(activity.target, activity.other) > 0.5;
      this.processedSamples = frameEnd;
      if (this.silence.hasTimedOut()) break;
      if (speech && !this.speechActive) {
        this.speechActive = true;
        this.invoke((): void => { this.callback.onSpeechBegin?.(); });
        if (this.closed) return;
      }
    }
    this.processedSamples = through;
    if (this.silence.hasTimedOut()) {
      if (final) {
        const empty = new AsrResult();
        empty.isLast = true;
        ResultAudioTimeline.record(empty, this.samplesAccepted);
        this.invoke((): void => { this.callback.onFinal?.('', empty.confidence); });
        if (!this.closed) this.invoke((): void => { this.callback.onFinalResult?.(empty); });
      }
      return;
    }
    for (let index = 0; index < result.endpoints.length; index++) {
      const endpoint = result.endpoints[index];
      if (this.options.targetEndpoints) {
        console.info(`[TargetEndpoint] reason=${endpoint.reason} owner=${endpoint.ownerStatus} endMs=${endpoint.endSample / 16} tokens=${endpoint.tokenEnd - endpoint.tokenStart}`);
      }
      if (this.closed) return;
      if (this.speechActive) {
        this.speechActive = false;
        this.invoke((): void => { this.callback.onEndpoint?.(); });
      }
      if (this.closed) return;
      if (endpoint.tokenStart !== this.nativeCommittedTokens) throw new Error('Invalid native committed token boundary');
      this.nativeCommittedTokens = endpoint.tokenEnd;
      const prepared = await this.prepareFinal(endpoint);
      if (this.closed || prepared === undefined) return;
      if (this.finishIntent || final) {
        const nonempty = prepared.rawText.length > 0 || prepared.tokens.length > 0;
        if (this.pendingFinal !== undefined && nonempty) {
          const previous = this.pendingFinal;
          this.pendingFinal = undefined;
          this.dispatchFinal(previous, false);
          if (this.closed) return;
        }
        // Retain only one prepared payload, never its PCM. Empty boundaries
        // still release their PCM without replacing a real promotable utterance.
        if (nonempty || this.pendingFinal === undefined ||
          (this.pendingFinal.rawText.length === 0 && this.pendingFinal.tokens.length === 0)) {
          this.pendingFinal = prepared;
        }
      } else this.dispatchFinal(prepared, false);
    }
    if (this.closed) return;
    if (final) {
      if (result.endpoints.length === 0) throw new Error('Native final flush omitted last endpoint');
      // A finish requested from the endpoint callback cannot emit last before
      // the dispatcher's already-queued PCM has drained. Promote only now.
      if (this.pendingFinal !== undefined) {
        const last = this.pendingFinal;
        this.pendingFinal = undefined;
        this.dispatchFinal(last, true);
      }
      return;
    }
    if (result.pendingTokenStart !== this.nativeCommittedTokens) throw new Error('Invalid native pending token boundary');
    const tokens = result.tokenTexts.slice(result.pendingTokenStart);
    if (this.options.sharedPreview) { this.deliverPartial(result.previewText ?? "", [], []); return; }
    this.deliverPartial(result.pendingText, tokens, result.timestamps.slice(result.pendingTokenStart));
  }

  private makeResult(text: string, tokens: string[] | undefined,
    timestamps: number[] | undefined, last: boolean): AsrResult {
    const result = new AsrResult();
    result.rawText = renderV95Text(text);
    result.text = result.rawText;
    result.tokens = tokens?.slice() ?? [];
    result.timestamps = timestamps?.slice() ?? [];
    result.isLast = last;
    return result;
  }

  private scoreKey(start: number, end: number): string { return `${start}:${end}`; }

  private copySegmentPcm(start: number, end: number): Float32Array {
    const wave = new Float32Array(end - start);
    let position = this.pcmStart;
    for (const part of this.pcm) {
      const begin = Math.max(start, position);
      const through = Math.min(end, position + part.length);
      if (through > begin) wave.set(part.subarray(begin - position, through - position), begin - start);
      position += part.length;
    }
    return wave;
  }

  private startScore(key: string, wave: Float32Array): Promise<PreparedSpeakerScore> {
    const existing = this.preparedScores.get(key);
    if (existing !== undefined) return existing;
    const score = this.options.score;
    const work = this.scoreTail.then(async (): Promise<PreparedSpeakerScore> => {
      if (this.closed || score === undefined) return {};
      try { return { value: await score(wave) }; }
      catch (error) { return { error: new Error(`${error}`) }; }
    });
    // Serial scoring keeps shared extractor ownership and CPU demand bounded;
    // this lane is independent of native ASR and public result delivery.
    this.scoreTail = work.then((): void => {});
    this.preparedScores.set(key, work);
    return work;
  }

  private pollScoreBoundaries(): void {
    if (this.closed || this.streamId === undefined || this.options.score === undefined) return;
    const boundaries: ScoreBoundary[] = V95ModelRegistry.backend.pollScoreBoundaries(this.streamId);
    for (const boundary of boundaries) {
      const start = boundary.startSample;
      const end = boundary.endSample;
      if (!Number.isInteger(start) || !Number.isInteger(end) || start < 0 || end < start || end > this.samplesAccepted) {
        throw new Error('Invalid native score boundary');
      }
      if (start < this.pcmStart || end === start || boundary.speechEndSample <= start) continue;
      const key = this.scoreKey(start, end);
      if (this.preparedScores.has(key) || this.preparedScores.size >= 128) continue;
      // Snapshot real PCM now. A later utterance/final may trim the source
      // buffer before this asynchronous extractor finishes.
      this.startScore(key, this.copySegmentPcm(start, end));
    }
  }

  private async prepareFinal(segment: Endpoint): Promise<AsrResult | undefined> {
    if (!Number.isInteger(segment.startSample) || !Number.isInteger(segment.endSample) ||
      segment.startSample < this.pcmStart || segment.endSample < segment.startSample ||
      segment.endSample > this.samplesAccepted || segment.tokenStart !== this.committedTokens ||
      segment.tokenEnd < segment.tokenStart) throw new Error('Invalid native endpoint PCM/token boundary');
    for (let i = 0; i < this.stablePartialTokens.length; i++) {
      if (segment.tokenTexts[i] !== this.stablePartialTokens[i]) throw new Error('Final changed a stable token');
    }
    const result = this.makeResult(segment.text, segment.tokenTexts, segment.timestamps, false);
    ResultAudioTimeline.record(result, segment.endSample);
    const key = this.scoreKey(segment.startSample, segment.endSample);
    if ((result.text.length > 0 || result.tokens.length > 0) &&
      segment.endSample > segment.startSample && this.options.score !== undefined) {
      const existing = this.preparedScores.get(key);
      const scored = await (existing !== undefined ? existing :
        this.startScore(key, this.copySegmentPcm(segment.startSample, segment.endSample)));
      if (scored.error !== undefined) throw scored.error;
      if (scored.value !== undefined && !Number.isFinite(scored.value)) throw new Error('Non-finite speaker score');
      result.speakerScore = scored.value;
    }
    if (this.closed) return undefined;
    this.options.normalize?.(result);
    if (this.closed) return undefined;
    // Release only committed PCM, retaining the true post-boundary suffix.
    const suffix: Float32Array[] = [];
    let position = this.pcmStart;
    for (const part of this.pcm) {
      const skip = Math.max(0, segment.endSample - position);
      if (skip < part.length) suffix.push(copyPcm(part.subarray(skip)));
      position += part.length;
    }
    this.pcm = suffix;
    this.pcmStart = segment.endSample;
    this.preparedScores.delete(key);
    this.committedTokens = segment.tokenEnd;
    this.lastPartial = '';
    this.stablePartialTokens = [];
    return result;
  }

  private dispatchFinal(result: AsrResult, last: boolean): void {
    // This payload has never been published; only its final dispatch sets last.
    result.isLast = last;
    if ((this.options.speakerVadEnabled ?? true) && result.speakerScore !== undefined &&
      result.speakerScore < (this.options.scoreThreshold ?? 0.35)) {
      result.isTargetSpeaker = false;
      result.rawText = '';
      result.text = '';
      result.textNormalization = undefined;
      result.tokens = [];
      result.timestamps = [];
      result.tokenConfidences = [];
      this.invoke((): void => { this.callback.onFinalRejected?.(result); });
      return;
    }
    this.invoke((): void => { this.callback.onFinal?.(result.text, result.confidence); });
    if (!this.closed) this.invoke((): void => { this.callback.onFinalResult?.(result); });
  }

  private observeInitialSpeech(samples: Float32Array): void {
    if (!this.silence.isArmed()) return;
    this.silence.observeAcousticSamples(samples);
    const merged = new Float32Array(this.initialVadCarry.length + samples.length);
    merged.set(this.initialVadCarry);
    merged.set(samples, this.initialVadCarry.length);
    let offset = 0;
    while (offset + 512 <= merged.length) {
      const window = copyPcm(merged.subarray(offset, offset + 512));
      let speech: boolean;
      if (this.options.speechDetector !== undefined) speech = this.options.speechDetector(window);
      else {
        const vad = this.initialVad;
        if (vad === undefined) throw new Error('Initial Silero VAD is not ready');
        vad.acceptWaveform(window);
        speech = vad.isDetected();
        while (!vad.isEmpty()) vad.pop();
      }
      this.silence.observeVad(512, speech);
      offset += 512;
      if (speech && !this.speechActive) {
        this.speechActive = true;
        this.invoke((): void => { this.callback.onSpeechBegin?.(); });
        if (this.closed) return;
      }
    }
    this.initialVadCarry = copyPcm(merged.subarray(offset));
  }

  private invoke(action: () => void): void {
    this.callbackDepth++;
    try { action(); }
    finally { this.callbackDepth--; }
  }

  private fail(error: Error): void {
    if (this.closed) return;
    this.closed = true;
    try { this.invoke((): void => { this.callback.onError?.(new AsrError(AsrErrorCode.DECODE_FAILED, `${error}`)); }); }
    finally { this.scheduleCleanup(); }
  }

  private scheduleCleanup(): void {
    if (this.cleanup !== undefined) return;
    this.cleanup = this.tail.catch((): void => {}).then(async (): Promise<void> => {
      if (this.scorePollTimer >= 0) { clearInterval(this.scorePollTimer); this.scorePollTimer = -1; }
      await this.deliveryTail.catch((): void => {});
      // Runtime/model leases cannot be released while an extractor still owns
      // a real PCM snapshot, including speculative work canceled before final.
      await this.scoreTail;
      this.preparedScores.clear();
      await V95ModelRegistry.run(async (): Promise<void> => {
        if (this.streamId !== undefined) {
          checked(await V95ModelRegistry.backend.closeStream(this.streamId));
          this.streamId = undefined;
        }
        if (this.retained) {
          await V95ModelRegistry.release();
          this.retained = false;
        }
      });
      this.pcm = [];
      this.pendingFinal = undefined;
      this.initialVadCarry = new Float32Array(0);
      if (this.initialVad !== undefined) {
        AmphionRuntime.releaseVad(this.initialVadKey, this.initialVad);
        this.initialVad = undefined;
      }
      this.lease.release();
      this.quiescent = true;
    });
    // A failed native close must keep the Runtime lease. Never claim quiescence.
    this.cleanup.catch((error: Error): void => {
      this.cleanup = undefined; // A later explicit close may retry; never retry or replay PCM.
      this.lease.recordCloseFailure((): Promise<void> => this.closeAsync(),
        new Error(`V95 native cleanup failed: ${error}`));
      this.callback.onDebug?.(`V95 cleanup failed: ${error}`);
    });
  }
}
