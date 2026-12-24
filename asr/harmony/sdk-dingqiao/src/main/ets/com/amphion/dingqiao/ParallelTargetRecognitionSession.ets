import { ParallelSlotIdentity } from './ParallelSlotIdentity';
import { AmphionRuntime, AsrSession, AsrCallback, AsrResult, AsrError, AsrErrorCode,
  AmphionMetrics, ResultAudioTimeline, ParallelDiarizationStream, ParallelSlotFrame } from 'amphion_asr';
import { RecognitionSessionBackend } from './SwitchableRecognitionSession';
import { SpeakerTimelineTurn } from './diarization/SpeakerDiarizationTranscriptState';
import { resolveParallelTargetText } from './ParallelTargetText';

class ParallelAsrCallback implements AsrCallback {
  onSessionStarted?: () => void;
  onSessionStopped?: () => void;
  onSpeechBegin?: () => void;
  onInitialSilenceTimeout?: () => void;
  onPartialResult?: (result: AsrResult) => void;
  onFinalResult?: (result: AsrResult) => void;
  onEndpoint?: () => void;
  onError?: (error: AsrError) => void;
  onMetrics?: (metrics: AmphionMetrics) => void;
}
interface ParallelIdentityRun { start: number; end: number; mask: number; slot: number; }
interface EvidenceWaiter { end: number; resolve: () => void; }
export interface ParallelTargetOptions {
  modelDirectory: string;
  registration: Float32Array;
  prepare: () => Promise<void>;
  /** First-level identity score on Sortformer single-speaker runs, not an extra whole-final gate. */
  scoreRun: (samples: Float32Array) => Promise<number | undefined>;
  threshold: number;
}

/** Experimental parallel recognizer: default ASR emits provisional all-speaker
 * partials; only final delivery waits for committed Sortformer identity evidence. */
export class ParallelTargetRecognitionSession implements RecognitionSessionBackend {
  private readonly callback: AsrCallback;
  private readonly options: ParallelTargetOptions;
  private readonly slotIdentity: ParallelSlotIdentity;
  private readonly asr: AsrSession;
  private readonly diar: ParallelDiarizationStream;
  private readonly lease = AmphionRuntime.retainSession();
  private closed: boolean = false;
  private stopping: boolean = false;
  private started: boolean = false;
  private completed: boolean = false;
  private samples: number = 0;
  private pcmStart: number = 0;
  private pcm: Float32Array[] = [];
  private pending: Float32Array[] = [];
  private pendingCount: number = 0;
  private confirmed: number = 0;
  private turns: SpeakerTimelineTurn[] = [];
  private waiters: EvidenceWaiter[] = [];
  private diarTail: Promise<void> = Promise.resolve();
  private deliveryTail: Promise<void> = Promise.resolve();
  private flushPromise?: Promise<void>;
  private finishPromise?: Promise<void>;
  private cleanup?: Promise<void>;
  private previousFinalEnd: number = 0;
  private pendingFinals: number = 0;
  private callbackDepth: number = 0;

  constructor(options: ParallelTargetOptions, callback: AsrCallback,
    createAsr: (proxy: AsrCallback) => AsrSession) {
    this.options = options; this.callback = callback;
    this.slotIdentity = new ParallelSlotIdentity(options.scoreRun);
    this.diar = new ParallelDiarizationStream(options.modelDirectory, options.registration, options.prepare);
    const proxy = new ParallelAsrCallback();
    proxy.onSessionStarted = (): void => {};
    proxy.onSpeechBegin = (): void => { this.invoke((): void => { callback.onSpeechBegin?.(); }); };
    proxy.onInitialSilenceTimeout = (): void => { this.invoke((): void => { callback.onInitialSilenceTimeout?.(); }); };
    proxy.onEndpoint = (): void => { this.invoke((): void => { callback.onEndpoint?.(); }); };
    proxy.onMetrics = (m: AmphionMetrics): void => { this.invoke((): void => { callback.onMetrics?.(m); }); };
    proxy.onError = (e: AsrError): void => { this.fail(e); };
    proxy.onPartialResult = (r: AsrResult): void => {
      // No identity wait: these words are explicitly provisional and may include other speakers.
      const deliver = (): void => {
        this.invoke((): void => { callback.onPartial?.(r.text); });
        this.invoke((): void => { callback.onPartialResult?.(r); });
      };
      if (this.pendingFinals === 0) deliver();
      else {
        const ordered = this.deliveryTail.then(deliver);
        this.deliveryTail = ordered;
        ordered.catch((e: Error): void => { this.fail(e); });
      }
    };
    proxy.onFinalResult = (r: AsrResult): void => { this.enqueueFinal(r); };
    proxy.onSessionStopped = (): void => {
      void this.flushDiar().then(async (): Promise<void> => {
        await this.deliveryTail;
        if (this.closed || this.completed) return;
        this.completed = true;
        this.invoke((): void => { callback.onSessionStopped?.(); });
        await this.closeAsync();
      }).catch((e: Error): void => { this.fail(e); });
    };
    try {
      this.asr = createAsr(proxy);
    } catch (error) {
      this.closed = true;
      void this.diar.close().then((): void => { this.lease.release(); },
        (): void => { this.lease.release(); });
      throw new Error(`${error}`);
    }
    this.diar.waitReady().catch((e: Error): void => { this.fail(e); });
  }
  private invoke(action: () => void): void {
    if (this.closed) return;
    this.callbackDepth++;
    try { action(); } finally { this.callbackDepth--; }
  }
  start(): void {
    if (this.started) return;
    this.started = true;
    void this.diar.waitReady().then((): void => {
      this.invoke((): void => { this.callback.onDebug?.('parallel-default-asr; provisional partials may include non-target; identity pending until final'); });
      this.invoke((): void => { this.callback.onSessionStarted?.(); });
    }).catch((e: Error): void => { this.fail(e); });
  }
  async acceptPcmBytesAsync(audio: ArrayBuffer): Promise<void> {
    if (audio.byteLength % 2 !== 0) throw new Error('PCM16 byte length must be even');
    const pcm = new Float32Array(audio.byteLength / 2); const view = new DataView(audio);
    for (let i = 0; i < pcm.length; i++) pcm[i] = view.getInt16(i * 2, true) / 32768;
    await this.acceptPcmFloatAsync(pcm);
  }
  async acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    if (this.closed || this.stopping || samples.length === 0) return;
    const copy = new Float32Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      if (!Number.isFinite(samples[i])) throw new Error('Non-finite PCM');
      copy[i] = samples[i];
    }
    if (this.samples - this.pcmStart + copy.length > 16000 * 60) throw new Error('Parallel identity backlog exceeded 60s');
    this.pcm.push(copy); this.samples += copy.length;
    this.pending.push(copy); this.pendingCount += copy.length;
    if (this.pendingCount >= 1600) this.queueDiar(false);
    // Independent lane: never await diarization or ERes2Net here.
    await this.asr.acceptPcmFloatAsync(copy);
  }
  private queueDiar(final: boolean): Promise<void> {
    const wave = new Float32Array(this.pendingCount); let offset = 0;
    for (const p of this.pending) { wave.set(p, offset); offset += p.length; }
    this.pending = []; this.pendingCount = 0;
    const task = this.diarTail.then(async (): Promise<void> => {
      if (this.closed) return;
      const frames = await this.diar.feed(wave, final);
      if (this.closed) return;
      await this.identify(frames);
      if (this.closed) return;
      if (final) this.confirmed = this.samples;
      this.resolveWaiters();
    });
    this.diarTail = task;
    task.catch((e: Error): void => { this.fail(e); }); return task;
  }
  private slicePcm(start: number, end: number): Float32Array {
    if (start < this.pcmStart || end > this.samples) throw new Error('Diarization PCM ownership mismatch');
    const wave = new Float32Array(end - start); let position = this.pcmStart;
    for (const p of this.pcm) {
      const from = Math.max(start, position), to = Math.min(end, position + p.length);
      if (to > from) wave.set(p.subarray(from - position, to - position), from - start);
      position += p.length;
    }
    return wave;
  }
  private async identify(frames: ParallelSlotFrame[]): Promise<void> {
    const runs: ParallelIdentityRun[] = [];
    const solo: Float32Array[][] = [[], [], [], []];
    let through = this.confirmed;
    let i = 0;
    while (i < frames.length && !this.closed) {
      const first = frames[i]; let mask = 0;
      for (let k = 0; k < 4; k++) if (first.probabilities[k] > 0.5) mask |= 1 << k;
      let end = i + 1;
      while (end < frames.length) {
        let next = 0;
        for (let k = 0; k < 4; k++) if (frames[end].probabilities[k] > 0.5) next |= 1 << k;
        if (next !== mask || Math.abs(frames[end].time - frames[end - 1].time - 0.01) > 0.001) break;
        end++;
      }
      const startSample = Math.round(first.time * 16000);
      const endSample = Math.min(this.samples, Math.round((frames[end - 1].time + 0.01) * 16000));
      if (startSample < through || endSample < startSample || endSample > this.samples) throw new Error('Invalid Sortformer frame clock');
      if (mask !== 0 && endSample > startSample) {
        let slot = -1;
        if ((mask & (mask - 1)) === 0) {
          for (let k = 0; k < 4; k++) if (mask === (1 << k)) slot = k;
          solo[slot].push(this.slicePcm(startSample, endSample));
        }
        runs.push({ start: startSample, end: endSample, mask, slot });
      }
      through = endSample; i = end;
    }
    const scores: (number | undefined)[] = [undefined, undefined, undefined, undefined];
    for (let slot = 0; slot < 4 && !this.closed; slot++) {
      let count = 0; for (const part of solo[slot]) count += part.length;
      if (count === 0) continue;
      const wave = new Float32Array(count); let offset = 0;
      for (const part of solo[slot]) { wave.set(part, offset); offset += part.length; }
      scores[slot] = await this.slotIdentity.update(slot, wave);
      if (scores[slot] !== undefined && !Number.isFinite(scores[slot])) throw new Error('Non-finite identity score');
    }
    if (this.closed) return;
    for (const run of runs) {
      const overlap = run.slot < 0;
      const score = overlap ? undefined : scores[run.slot];
      const speaker = score === undefined ? 'UNKNOWN' : score >= this.options.threshold ? 'S1' : 'S2';
      this.turns.push({ beginTime: run.start / 16, endTime: run.end / 16,
        speakerId: speaker, secondarySpeakerIds: overlap ? ['UNKNOWN_SECONDARY'] : [], confidence: 0, overlap });
    }
    this.confirmed = through;
  }
  private resolveWaiters(): void {
    const waiting: EvidenceWaiter[] = [];
    for (const w of this.waiters) { if (this.closed || w.end <= this.confirmed) w.resolve(); else waiting.push(w); }
    this.waiters = waiting;
  }
  private waitThrough(end: number): Promise<void> {
    if (this.closed || end <= this.confirmed) return Promise.resolve();
    return new Promise<void>((resolve: () => void): void => { this.waiters.push({ end, resolve }); });
  }
  private flushDiar(): Promise<void> {
    if (this.flushPromise === undefined) this.flushPromise = this.queueDiar(true);
    return this.flushPromise;
  }
  private enqueueFinal(source: AsrResult): void {
    const end = ResultAudioTimeline.endSample(source);
    if (end === undefined || end > this.samples || end < this.previousFinalEnd) {
      this.fail(new Error('ASR final omitted valid original PCM boundary')); return;
    }
    const begin = this.previousFinalEnd; this.previousFinalEnd = end;
    const frozen = new AsrResult(); frozen.rawText = source.rawText; frozen.text = source.text;
    frozen.tokens = source.tokens.slice(); frozen.timestamps = source.timestamps.slice();
    frozen.tokenConfidences = source.tokenConfidences.slice(); frozen.confidence = source.confidence;
    frozen.textNormalization = source.textNormalization; frozen.isLast = source.isLast;
    if (frozen.isLast) { this.stopping = true; void this.flushDiar(); }
    this.pendingFinals++;
    const task = this.deliveryTail.then(async (): Promise<void> => {
      await this.waitThrough(end);
      if (this.closed) return;
      const decision = resolveParallelTargetText({ rawText: frozen.rawText, text: frozen.text,
        tokens: frozen.tokens, tokenTimesMs: frozen.timestamps.map((t: number): number => t * 1000),
        beginTime: begin / 16, endTime: end / 16, audioEndTime: end / 16,
        textNormalization: frozen.textNormalization }, this.turns.filter((t: SpeakerTimelineTurn): boolean => t.endTime > begin / 16));
      if (decision.changed) {
        frozen.rawText = decision.rawText; frozen.text = decision.text;
        // No invented token/time mapping after text-span selection.
        frozen.tokens = []; frozen.timestamps = []; frozen.tokenConfidences = []; frozen.textNormalization = undefined;
      }
      frozen.isTargetSpeaker = decision.uncertain ? undefined : !decision.rejected;
      if (decision.uncertain) frozen.confidence = 0;
      ResultAudioTimeline.record(frozen, end);
      this.invoke((): void => { this.callback.onDebug?.(`parallel-identity-final uncertain=${decision.uncertain} rejected=${decision.rejected}`); });
      if (decision.rejected) this.invoke((): void => { this.callback.onFinalRejected?.(frozen); });
      else {
        this.invoke((): void => { this.callback.onPartial?.(frozen.text); });
        const correctedPartial = new AsrResult();
        correctedPartial.text = frozen.text; correctedPartial.rawText = frozen.rawText;
        correctedPartial.tokens = frozen.tokens.slice(); correctedPartial.timestamps = frozen.timestamps.slice();
        correctedPartial.confidence = frozen.confidence; correctedPartial.isLast = false;
        this.invoke((): void => { this.callback.onPartialResult?.(correctedPartial); });
        this.invoke((): void => { this.callback.onFinal?.(frozen.text, frozen.confidence); });
        this.invoke((): void => { this.callback.onFinalResult?.(frozen); });
      }
      this.trim(end); this.pendingFinals--;
    });
    this.deliveryTail = task; task.catch((e: Error): void => { this.fail(e); });
  }
  private trim(end: number): void {
    const suffix: Float32Array[] = []; let position = this.pcmStart;
    for (const p of this.pcm) {
      const skip = Math.max(0, end - position);
      if (skip < p.length) suffix.push(p.slice(skip)); position += p.length;
    }
    this.pcm = suffix; this.pcmStart = end;
    this.turns = this.turns.filter((t: SpeakerTimelineTurn): boolean => t.endTime > end / 16);
  }
  requestStopFromCallback(): void { if (this.callbackDepth > 0) this.asr.requestStopFromCallback(); }
  stopAsync(): Promise<void> {
    if (this.finishPromise !== undefined) return this.finishPromise;
    this.stopping = true;
    this.finishPromise = (async (): Promise<void> => {
      await this.asr.stopAsync(); await this.flushDiar(); await this.deliveryTail;
      if (!this.closed && !this.completed) { this.completed = true; this.invoke((): void => { this.callback.onSessionStopped?.(); }); }
      await this.closeAsync();
    })(); return this.finishPromise;
  }
  close(): void {
    this.closed = true; this.asr.close(); this.resolveWaiters(); void this.closeAsync();
  }
  closeAsync(): Promise<void> {
    if (this.cleanup !== undefined) return this.cleanup;
    this.closed = true; this.asr.close(); this.resolveWaiters();
    this.cleanup = (async (): Promise<void> => {
      await this.diarTail.catch((): void => {}); await this.deliveryTail.catch((): void => {});
      await this.diar.close(); this.pcm = []; this.pending = []; this.turns = []; this.slotIdentity.clear(); this.lease.release();
    })(); return this.cleanup;
  }
  private fail(error: Error | AsrError): void {
    if (this.closed) return;
    this.invoke((): void => { this.callback.onError?.(error instanceof AsrError ? error : new AsrError(AsrErrorCode.DECODE_FAILED, `${error}`)); });
    this.close();
  }
}
