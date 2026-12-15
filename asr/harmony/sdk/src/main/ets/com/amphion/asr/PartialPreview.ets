import { OnlineRecognizer, OnlineStream, Samples } from 'sherpa_onnx';
import { Logger } from './RuntimeSupport';

/**
 * 首字占位预览（与安卓 PartialPreview 同规则）：只为会话第一句，在开口后尽早给出一个字，
 * 随后由正式结果替换。
 *
 * 预览字不是识别结果：预览流以很重的空白惩罚 greedy 解码（sherpa 补丁 0043/0044），从极少的音频
 * 也会吐字，内容大多与实际所说无关，只取第一个字（英文取第一个词）。
 *
 * 时序：能量检测（自适应底噪）先于 VAD 判定开口约 0.2 s 触发，立即异步解码；结果先扣住，
 * 等 VAD 判定开口（[start]）后才发布。VAD 未判定开口的触发视为噪声，超时作废。
 * 本会话一旦出过非空文字（预览或正式 partial/final），[finishForSession] 后不再启动。
 *
 * 调用方在释放 stream / Runtime 前必须等 [pending] 归零（或 await [settle]），因为预览解码仍在使用
 * 同一个 recognizer。
 */
export class PartialPreview {
  static readonly HISTORY_MS: number = 600;
  static readonly ENERGY_WINDOW_MS: number = 20;
  static readonly ENERGY_WINDOWS: number = 3;
  static readonly ENERGY_RATIO: number = 4;
  static readonly ENERGY_MIN_RMS: number = 0.002;
  static readonly UNCONFIRMED_TIMEOUT_MS: number = 800;
  static readonly TAIL_MS: number = 800;
  static readonly MAX_AUDIO_MS: number = 2500;
  static readonly PREVIEW_GREEDY_OPTION: string = 'amphion.preview_greedy';
  static readonly PREVIEW_BLANK_PENALTY_OPTION: string = 'amphion.preview_blank_penalty';
  /** 预览空白惩罚：主机实测 12 时开口后 120 ms 音频即 100% 吐字（字多与实际无关）。 */
  static readonly BLANK_PENALTY: string = '12';

  private readonly recognizer: OnlineRecognizer;
  private readonly sampleRate: number;
  private readonly sessionId: number;
  private readonly publish: (token: number, text: string) => void;
  private readonly onSettled: () => void;
  private readonly history: Float32Array;
  private readonly windowSamples: number;
  private historyLen: number = 0;
  private historyPos: number = 0;
  private buffer: Float32Array | undefined = undefined;
  private bufferLen: number = 0;
  private samplesSinceTrigger: number = 0;
  private token: number = 0;
  private activeToken: number = -1;
  private confirmed: boolean = false;
  private heldText: string | undefined = undefined;
  private resultPending: boolean = false;
  private sessionDone: boolean = false;
  private windowSquareSum: number = 0;
  private windowFill: number = 0;
  private noiseFloor: number = -1;
  private loudWindows: number = 0;
  private inFlight: Promise<void> | undefined = undefined;

  constructor(recognizer: OnlineRecognizer, sampleRate: number, sessionId: number,
    publish: (token: number, text: string) => void, onSettled: () => void) {
    this.recognizer = recognizer;
    this.sampleRate = sampleRate;
    this.sessionId = sessionId;
    this.publish = publish;
    this.onSettled = onSettled;
    this.history = new Float32Array(Math.floor(sampleRate * PartialPreview.HISTORY_MS / 1000));
    this.windowSamples = Math.floor(sampleRate * PartialPreview.ENERGY_WINDOW_MS / 1000);
  }

  pending(): number {
    return this.inFlight !== undefined ? 1 : 0;
  }

  observe(samples: Float32Array): void {
    const n = samples.length;
    if (n === 0 || this.sessionDone) return;
    for (let i = 0; i < n; i++) {
      const s = samples[i];
      this.history[this.historyPos] = s;
      this.historyPos = (this.historyPos + 1) % this.history.length;
      this.windowSquareSum += s * s;
      this.windowFill += 1;
      if (this.windowFill === this.windowSamples) {
        this.onEnergyWindow(Math.sqrt(this.windowSquareSum / this.windowFill));
        this.windowSquareSum = 0;
        this.windowFill = 0;
      }
    }
    this.historyLen = Math.min(this.history.length, this.historyLen + n);
    const buf = this.buffer;
    if (buf === undefined) return;
    const take = Math.min(n, buf.length - this.bufferLen);
    if (take > 0) {
      buf.set(take === n ? samples : samples.subarray(0, take), this.bufferLen);
      this.bufferLen += take;
    }
    this.samplesSinceTrigger += n;
    // 未被 VAD 确认的触发超时作废，按噪声处理。
    if (!this.confirmed &&
      this.samplesSinceTrigger >= Math.floor(this.sampleRate * PartialPreview.UNCONFIRMED_TIMEOUT_MS / 1000)) {
      this.stop();
      return;
    }
    this.maybeLaunch();
  }

  /** VAD 判定开口：确认本轮预览；已扣住的字立即发布，尚未触发则现在开始。 */
  start(): void {
    if (this.sessionDone) return;
    if (this.activeToken < 0) this.begin();
    this.confirmed = true;
    const text = this.heldText;
    if (text === undefined) {
      this.maybeLaunch();
      return;
    }
    this.heldText = undefined;
    this.resultPending = true;
    // 调用方在 start() 之后才回调 onSpeechBegin；放到微任务里发布，保证预览字排在 SPEECH_BEGIN 之后。
    const token = this.activeToken;
    Promise.resolve().then((): void => this.publish(token, text));
  }

  /** 本轮预览作废（endpoint/final/finish）；下一次开口仍可再试。 */
  stop(): void {
    if (this.activeToken < 0) return;
    this.activeToken = -1;
    this.token += 1;
    this.confirmed = false;
    this.heldText = undefined;
    this.buffer = undefined;
    this.bufferLen = 0;
  }

  /** 本会话已出过非空文字：本轮作废，且之后不再启动。 */
  finishForSession(): void {
    this.sessionDone = true;
    this.stop();
  }

  isCurrent(token: number): boolean {
    return this.activeToken === token && this.token === token;
  }

  /** 等在飞的预览解码落定（之后不会再触碰 recognizer，除非再次触发）。 */
  async settle(): Promise<void> {
    while (this.inFlight !== undefined) await this.inFlight;
  }

  private onEnergyWindow(rms: number): void {
    if (this.noiseFloor < 0) this.noiseFloor = rms;
    const floor = this.noiseFloor;
    if (rms > Math.max(floor * PartialPreview.ENERGY_RATIO, PartialPreview.ENERGY_MIN_RMS)) {
      this.loudWindows += 1;
      if (this.loudWindows === PartialPreview.ENERGY_WINDOWS && this.activeToken < 0) this.begin();
    } else {
      this.loudWindows = 0;
      this.noiseFloor = rms > floor ? floor * 0.95 + rms * 0.05 : rms;
    }
  }

  private begin(): void {
    this.token += 1;
    this.activeToken = this.token;
    this.confirmed = false;
    this.heldText = undefined;
    this.resultPending = false;
    const buf = new Float32Array(Math.floor(this.sampleRate * PartialPreview.MAX_AUDIO_MS / 1000));
    const begin = (this.historyPos - this.historyLen + this.history.length) % this.history.length;
    for (let i = 0; i < this.historyLen; i++) buf[i] = this.history[(begin + i) % this.history.length];
    this.buffer = buf;
    this.bufferLen = this.historyLen;
    this.samplesSinceTrigger = 0;
    this.maybeLaunch();
  }

  private maybeLaunch(): void {
    if (this.activeToken < 0 || this.resultPending || this.heldText !== undefined ||
      this.inFlight !== undefined) return;
    const buf = this.buffer;
    if (buf === undefined) return;
    if (this.bufferLen >= buf.length) {
      this.stop();
      return;
    }
    this.runAttempt(this.activeToken, buf.slice(0, this.bufferLen));
  }

  private runAttempt(token: number, pcm: Float32Array): void {
    let stream: OnlineStream | undefined = undefined;
    const task = (async (): Promise<void> => {
      stream = this.recognizer.createStream();
      // native 对带此选项的单流用 greedy 解码、不挂热词（补丁 0043），并用重空白惩罚（补丁 0044）。
      stream.setOption(PartialPreview.PREVIEW_GREEDY_OPTION, '1');
      stream.setOption(PartialPreview.PREVIEW_BLANK_PENALTY_OPTION, PartialPreview.BLANK_PENALTY);
      stream.acceptWaveform({ samples: pcm, sampleRate: this.sampleRate } as Samples);
      const tail = new Float32Array(Math.floor(this.sampleRate * PartialPreview.TAIL_MS / 1000));
      stream.acceptWaveform({ samples: tail, sampleRate: this.sampleRate } as Samples);
      stream.inputFinished();
      await this.recognizer.decodeAsync(stream);
      const text = PartialPreview.firstUnit(this.recognizer.getResult(stream).text);
      if (text.length === 0 || !this.isCurrent(token) || this.resultPending) return;
      Logger.metric(`kind=PREVIEW action=ready sessionId=${this.sessionId} ` +
        `audioMs=${Math.round(pcm.length * 1000 / this.sampleRate)} confirmed=${this.confirmed}`);
      if (!this.confirmed) {
        this.heldText = text;
        return;
      }
      // 不在这里 stop：调用方复核 isCurrent 后发布，再 finishForSession。
      this.resultPending = true;
      this.publish(token, text);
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
      this.inFlight = undefined;
      this.onSettled();
      this.maybeLaunch();
    });
    this.inFlight = task;
  }

  /** 预览只发第一个字；以拉丁字母或数字开头时发第一个词。 */
  static firstUnit(text: string): string {
    const t = text.trim();
    if (t.length === 0) return '';
    const m = t.match(/^[A-Za-z0-9][A-Za-z0-9']*/);
    if (m !== null) return m[0];
    const cp = t.codePointAt(0) as number;
    return String.fromCodePoint(cp);
  }
}
