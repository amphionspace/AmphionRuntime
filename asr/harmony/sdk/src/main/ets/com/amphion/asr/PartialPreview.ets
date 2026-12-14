import { OnlineRecognizer, OnlineStream, Samples } from 'sherpa_onnx';
import { Logger } from './RuntimeSupport';

/**
 * 首字预览（与安卓 PartialPreview 同规则）：VAD 判定开口后，用同一个 recognizer 另建临时
 * stream，把开口前后已到的 PCM 补静音收尾、以 greedy 不带热词异步解码一次，非空文本作为一条 partial 提前发布。
 *
 * 正式 stream 不受影响：临时 stream 用完即关闭，预览文本只走 partial，不进 final、声纹、
 * vadBegin 或时长计数。每句最多发布一次；正式 stream 出现非空 partial、endpoint、final、
 * finish 或关闭后，本句预览作废，迟到的结果按 token 丢弃。调用方在释放 stream / Runtime 前
 * 必须等 [pending] 归零（或 await [settle]），因为预览解码仍在使用同一个 recognizer。
 */
export class PartialPreview {
  static readonly HISTORY_MS: number = 600;
  static readonly FIRST_WAIT_MS: number = 150;
  static readonly TAIL_MS: number = 800;
  static readonly MAX_AUDIO_MS: number = 2500;
  static readonly PREVIEW_GREEDY_OPTION: string = 'amphion.preview_greedy';

  private readonly history: Float32Array;
  private historyLen: number = 0;
  private historyPos: number = 0;
  private buffer: Float32Array | undefined = undefined;
  private bufferLen: number = 0;
  private samplesSinceStart: number = 0;
  private token: number = 0;
  private activeToken: number = -1;
  private attemptQueued: boolean = false;
  private inFlight: Promise<void> | undefined = undefined;
  private pendingCount: number = 0;

  private readonly recognizer: OnlineRecognizer;
  private readonly sampleRate: number;
  private readonly sessionId: number;
  private readonly publish: (token: number, text: string) => void;
  private readonly onSettled: () => void;

  constructor(recognizer: OnlineRecognizer, sampleRate: number, sessionId: number,
    publish: (token: number, text: string) => void, onSettled: () => void) {
    this.recognizer = recognizer;
    this.sampleRate = sampleRate;
    this.sessionId = sessionId;
    this.publish = publish;
    this.onSettled = onSettled;
    this.history = new Float32Array(Math.floor(sampleRate * PartialPreview.HISTORY_MS / 1000));
  }

  pending(): number {
    return this.pendingCount;
  }

  observe(samples: Float32Array): void {
    const n = samples.length;
    if (n === 0) return;
    for (let i = 0; i < n; i++) {
      this.history[this.historyPos] = samples[i];
      this.historyPos = (this.historyPos + 1) % this.history.length;
    }
    this.historyLen = Math.min(this.history.length, this.historyLen + n);
    const buf = this.buffer;
    if (buf === undefined) return;
    const take = Math.min(n, buf.length - this.bufferLen);
    if (take > 0) {
      buf.set(take === n ? samples : samples.subarray(0, take), this.bufferLen);
      this.bufferLen += take;
    }
    this.samplesSinceStart += n;
    this.maybeAttempt();
  }

  start(): void {
    if (this.activeToken >= 0) return;
    this.token += 1;
    this.activeToken = this.token;
    const buf = new Float32Array(Math.floor(this.sampleRate * PartialPreview.MAX_AUDIO_MS / 1000));
    const begin = (this.historyPos - this.historyLen + this.history.length) % this.history.length;
    for (let i = 0; i < this.historyLen; i++) buf[i] = this.history[(begin + i) % this.history.length];
    this.buffer = buf;
    this.bufferLen = this.historyLen;
    this.samplesSinceStart = 0;
    this.attemptQueued = false;
    this.maybeAttempt();
  }

  stop(): void {
    if (this.activeToken < 0) return;
    this.activeToken = -1;
    this.token += 1;
    this.buffer = undefined;
    this.bufferLen = 0;
  }

  isCurrent(token: number): boolean {
    return this.activeToken === token && this.token === token;
  }

  /** 等在飞的预览解码落定（不会再触碰 recognizer）。 */
  async settle(): Promise<void> {
    while (this.inFlight !== undefined) await this.inFlight;
  }

  private maybeAttempt(): void {
    if (this.activeToken < 0 || this.attemptQueued || this.inFlight !== undefined) return;
    if (this.samplesSinceStart < this.sampleRate * PartialPreview.FIRST_WAIT_MS / 1000) return;
    this.attemptQueued = true;
    this.runAttempt(this.activeToken);
  }

  private runAttempt(token: number): void {
    const buf = this.buffer;
    if (buf === undefined || !this.isCurrent(token)) return;
    const pcm = buf.slice(0, this.bufferLen);
    let stream: OnlineStream | undefined = undefined;
    this.pendingCount += 1;
    const task: Promise<void> = (async (): Promise<void> => {
      stream = this.recognizer.createStream();
      // 预览只求早出字：native 对带此选项的单流用 greedy 解码、不挂热词（sherpa 补丁 0043）。
      stream.setOption(PartialPreview.PREVIEW_GREEDY_OPTION, '1');
      stream.acceptWaveform({ samples: pcm, sampleRate: this.sampleRate } as Samples);
      const tail = new Float32Array(Math.floor(this.sampleRate * PartialPreview.TAIL_MS / 1000));
      stream.acceptWaveform({ samples: tail, sampleRate: this.sampleRate } as Samples);
      stream.inputFinished();
      await this.recognizer.decodeAsync(stream);
      const text = this.recognizer.getResult(stream).text;
      if (text.trim().length > 0) {
        Logger.metric(`kind=PREVIEW action=ready sessionId=${this.sessionId} ` +
          `audioMs=${Math.round(pcm.length * 1000 / this.sampleRate)}`);
        this.publish(token, text);
        return;
      }
      if (!this.isCurrent(token)) return;
      if (this.bufferLen >= buf.length) {
        this.stop();
        return;
      }
      // 没出字：本次落定后立即带上新到的音频再试（见 finally）。
      this.attemptQueued = false;
    })().catch((e: Object): void => {
      Logger.w(`session ${this.sessionId} preview decode failed: ${e}`);
      if (this.isCurrent(token)) this.stop();
    }).finally((): void => {
      const s = stream as OnlineStream | undefined;
      if (s !== undefined) {
        try { s.close(); } catch (closeError) {
          Logger.w(`session ${this.sessionId} preview stream close failed: ${closeError}`);
        }
      }
      this.pendingCount -= 1;
      if (this.inFlight === task) this.inFlight = undefined;
      this.onSettled();
      this.maybeAttempt();
    });
    this.inFlight = task;
  }
}
