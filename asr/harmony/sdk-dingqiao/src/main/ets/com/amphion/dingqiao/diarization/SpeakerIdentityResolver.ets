import { DiarizationPcmWindow, PCM_WINDOW_RETAIN_SECONDS } from './DiarizationPcmWindow';
import { SpeakerIdentityAssigner } from 'amphion_asr';

// 本文件是 .ets：它要从 'amphion_asr' 导入分配器，而 ArkTS 不允许 .ts 文件导入 ArkTS 模块
// （实测报 10605999 "Importing ArkTS files in JS and TS files is forbidden"）。
//
// 把 Sortformer 的发言段换成声纹身份：取回该段音频 -> 算嵌入 -> 增量分配。
//
// 嵌入函数是**注入**的，不在这里加载模型：既让本文件能在没有 38 MB 声纹模型的环境下完整
// 单测，也让调用方复用 AmphionRuntime 的共享 extractor 池（模型只加载一次）。
//
// 时序约束：嵌入必须在**会话期间**逐段算完，提交与收尾路径只做分配器那几微秒的算术。
// 原因是收尾路径余量很小——对外声明 1.1~2.4 s，实测 1652~1732 ms，压测预算 2000 ms，
// 只剩约 300 ms，把嵌入堆在 finish 会顶破它。

/** 给一段 16 kHz 单声道音频算声纹嵌入；算不出时返回 undefined。 */
export type SpeakerEmbedFn = (samples: Float32Array) => Float32Array | undefined;

/** 未赋身份。与公开 speakerIndex 的"不确定"取值一致。 */
export const IDENTITY_UNRESOLVED: number = -1;

/**
 * 轨道区间 [beginMs, endMs] 内有没有独立于分割模型的语音证据。调用方用 ASR token 时间戳实现。
 *
 * 为什么需要它（客户 #29）：Sortformer 会把录音开头的按键声/环境声报成一段 1.3 s 的"发言"
 * （Mate 80 真机：0–1330 ms，期间 VAD 无语音、ASR 无 token），它第一个到达，就领走了身份 0，
 * 三位真实说话人于是成了「角色2 / 角色3 / 角色4」。身份号是公开冻结的，必须在开号之前把关。
 */
export type SpeechEvidenceFn = (beginMs: number, endMs: number) => boolean;

/** 已算出嵌入、但还没有语音证据的轨道；ASR final 到达后重试分配。 */
class PendingIdentity {
  track: number[];
  embedding: Float32Array;

  constructor(track: number[], embedding: Float32Array) {
    this.track = track;
    this.embedding = embedding;
  }
}

/**
 * 每段最多送多少秒音频去算嵌入。
 *
 * 声纹嵌入几秒就饱和，不需要整段。实测（丁桥 4 条、143 个发言段）：不截断 34/34 对判对、
 * 送入 506 s 音频、最大单段 1136 KB；截到 3 s 仍是 34/34，送入降到 327 s、单段 188 KB、
 * 嵌入耗时降约 37%；截到 1 s 才掉到 32/34。取 3 s 是在"2 s 仍满分"之上留一档余量。
 *
 * 这条直接针对真机实测的内核 HWM 峰值比 model 模式高 141 MB —— 每段切出整段音频，
 * 143 段累计几十 MB 瞬时 ArkTS 堆。
 */
export const IDENTITY_EMBED_MAX_SECONDS: number = 3;

export class SpeakerIdentityResolver {
  private readonly window: DiarizationPcmWindow;
  private readonly assigner: SpeakerIdentityAssigner;
  private readonly embed: SpeakerEmbedFn;
  /** 取不到音频的段数，用于诊断：持续非零说明保留窗太短或轨道报得太晚。 */
  private audioMisses: number = 0;
  /** 嵌入失败的段数。 */
  private embedFailures: number = 0;
  /** 已算出嵌入、等语音证据的轨道（按到达顺序）。 */
  private pending: PendingIdentity[] = [];
  /** 因没有语音证据而推迟分配的段数（诊断）。 */
  private deferred: number = 0;
  /** 停顿切分出的后续子段 key（begin_end_slot），用于关闭块边界同槽位续接。 */
  private pauseSplitKeys: Set<string> = new Set<string>();
  private readonly sampleRatePerMs: number;

  constructor(sampleRate: number, maxSpeakers: number, embed: SpeakerEmbedFn,
    retainSeconds: number = PCM_WINDOW_RETAIN_SECONDS) {
    this.window = new DiarizationPcmWindow(sampleRate, retainSeconds);
    this.assigner = new SpeakerIdentityAssigner(maxSpeakers);
    this.embed = embed;
    this.sampleRatePerMs = Math.max(1, Math.floor(sampleRate / 1000));
  }

  private trackKey(track: number[]): string {
    return `${track[0]}_${track[1]}_${track[2]}`;
  }

  /**
   * 对长轨道按声学静音停顿切分，以拆开 Sortformer 误并入同槽位的多人连续说话。
   * 仅切在满足双方最短时长（>= 1 s）的静音中点，不挖空时间轴；切出的后续子段关闭块边界同槽位续接。
   */
  splitTracksOnPauses(tracks: number[][], asrBoundaryTimesMs: number[] = []): number[][] {
    if (tracks.length === 0) return tracks;
    const result: number[][] = [];
    for (const track of tracks) {
      if (track[1] - track[0] < 2200) {
        result.push(track);
        continue;
      }
      const samples = this.window.slice(track[0], track[1]);
      if (samples === undefined) {
        result.push(track);
        continue;
      }
      const splitPoints = this.findPauseSplitPoints(track[0], track[1], samples, asrBoundaryTimesMs);
      if (splitPoints.length === 0) {
        result.push(track);
        continue;
      }
      const origWasSplit = this.pauseSplitKeys.has(this.trackKey(track));
      let curBegin = track[0];
      let first = true;
      for (const cutMs of splitPoints) {
        const sub: number[] = track.length > 3 ? [curBegin, cutMs, track[2], track[3]] : [curBegin, cutMs, track[2]];
        if (!first || origWasSplit) this.pauseSplitKeys.add(this.trackKey(sub));
        result.push(sub);
        curBegin = cutMs;
        first = false;
      }
      const tail: number[] = track.length > 3 ? [curBegin, track[1], track[2], track[3]] : [curBegin, track[1], track[2]];
      this.pauseSplitKeys.add(this.trackKey(tail));
      result.push(tail);
    }
    return result;
  }

  private findPauseSplitPoints(
    beginTimeMs: number,
    endTimeMs: number,
    samples: Float32Array,
    asrBoundaryTimesMs: number[],
  ): number[] {
    const stepMs = 20;
    const winMs = 50;
    const stepSamples = stepMs * this.sampleRatePerMs;
    const winSamples = winMs * this.sampleRatePerMs;
    if (samples.length < winSamples) return [];
    const frameDbs: number[] = [];
    for (let pos = 0; pos + winSamples <= samples.length; pos += stepSamples) {
      let sumSq = 0;
      for (let i = pos; i < pos + winSamples; i++) {
        const v = samples[i];
        sumSq += v * v;
      }
      const meanSq = sumSq / winSamples;
      frameDbs.push(10 * Math.log10(Math.max(meanSq, 1e-12)));
    }
    if (frameDbs.length === 0) return [];
    const sortedDbs = frameDbs.slice().sort((a, b) => a - b);
    const p75 = sortedDbs[Math.floor((sortedDbs.length * 3) / 4)];
    const silThresh = Math.min(-40.0, p75 - 16.0);

    const silRuns: number[][] = [];
    let runStart = -1;
    for (let i = 0; i < frameDbs.length; i++) {
      if (frameDbs[i] <= silThresh) {
        if (runStart < 0) runStart = i;
      } else if (runStart >= 0) {
        const count = i - runStart;
        if (count >= 7) {
          const sb = beginTimeMs + runStart * stepMs;
          const se = beginTimeMs + (i - 1) * stepMs + winMs;
          silRuns.push([sb, se, count]);
        }
        runStart = -1;
      }
    }
    if (runStart >= 0) {
      const count = frameDbs.length - runStart;
      if (count >= 7) {
        const sb = beginTimeMs + runStart * stepMs;
        const se = beginTimeMs + (frameDbs.length - 1) * stepMs + winMs;
        silRuns.push([sb, se, count]);
      }
    }
    if (silRuns.length === 0) return [];

    const cuts: number[] = [];
    let curBegin = beginTimeMs;
    for (const run of silRuns) {
      const sb = run[0], se = run[1], count = run[2];
      const cut = Math.floor(se / 10) * 10;
      const hasAsrGuide = asrBoundaryTimesMs.some(t => cut >= t - 700 && cut <= t + 200);
      const requiredFrames = hasAsrGuide ? 7 : 12;
      if (count < requiredFrames) continue;
      if (sb - curBegin >= 1000 && endTimeMs - se >= 1000 && cut > curBegin && cut < endTimeMs) {
        cuts.push(cut);
        curBegin = cut;
      }
    }
    return cuts;
  }

  /** 分流一份近期 PCM。必须与喂给推理客户端的是同一批字节、同一顺序。 */
  appendAudio(pcm: ArrayBuffer): void {
    this.window.append(pcm);
  }

  /**
   * 给一批 final 轨道定身份，返回与入参**同序**的身份数组。
   *
   * 轨道内部按起始时间排序后再分配：分配器是增量的，顺序会影响编号，而 Sortformer 是按
   * 槽位报 runs 的（槽位 0 的全部、再槽位 1 的……），不排序会把到达顺序弄乱。
   *
   * 取不到音频或嵌入失败的段返回 [IDENTITY_UNRESOLVED]，不猜。
   */
  resolve(tracks: number[][], hasSpeechEvidence?: SpeechEvidenceFn): number[] {
    const order: number[] = [];
    for (let index = 0; index < tracks.length; index++) order.push(index);
    order.sort((a, b) => tracks[a][0] - tracks[b][0]);

    const identities: number[] = new Array<number>(tracks.length).fill(IDENTITY_UNRESOLVED);
    for (const index of order) {
      const track = tracks[index];
      // 只取 IDENTITY_EMBED_MAX_SECONDS 秒：嵌入几秒即饱和，截断同时降内存与原生算力。
      // 取**中间**而不是开头：Sortformer 报的 run 起点常早于实际语音，从开头切会取到静音，
      // 嵌入与同人其它段相似度趋近 0，于是把一个人拆成多个身份（缺陷 #77）。
      const durationMs = Math.max(0, track[1] - track[0]);
      const embedMs = Math.min(durationMs, IDENTITY_EMBED_MAX_SECONDS * 1000);
      const begin = track[0] + (durationMs - embedMs) / 2;
      const samples = this.window.slice(begin, begin + embedMs);
      if (samples === undefined) {
        this.audioMisses += 1;
        continue;
      }
      const embedding = this.embed(samples);
      if (embedding === undefined || embedding.length === 0) {
        this.embedFailures += 1;
        continue;
      }
      // 没有语音证据的段不进分配器：既不开新身份，也不更新质心。嵌入已算好，证据
      // （ASR final）到了由 retryPending 补分配；始终没有证据的段保持 -1，落到 UNKNOWN。
      if (hasSpeechEvidence !== undefined && !hasSpeechEvidence(track[0], track[1])) {
        this.pending.push(new PendingIdentity(track, embedding));
        this.deferred += 1;
        continue;
      }
      const allowCont = !this.pauseSplitKeys.has(this.trackKey(track));
      const decision = this.assigner.assign(embedding, (track[1] - track[0]) / 1000,
        track[0] / 1000, track[1] / 1000, track[2], allowCont);
      this.pauseSplitKeys.delete(this.trackKey(track));
      identities[index] = decision.identity;
    }
    return identities;
  }

  /**
   * 给已有语音证据的待定轨道补分配，身份直接写回 track[3]（与 resolve 的写回位置相同）。
   * 按到达顺序处理，返回本次分配的段数。调用时机：每个 ASR final 到达后、下一批轨道分配前。
   */
  retryPending(hasSpeechEvidence: SpeechEvidenceFn): number {
    if (this.pending.length === 0) return 0;
    const remaining: PendingIdentity[] = [];
    let assigned = 0;
    for (const item of this.pending) {
      if (!hasSpeechEvidence(item.track[0], item.track[1])) {
        remaining.push(item);
        continue;
      }
      const allowCont = !this.pauseSplitKeys.has(this.trackKey(item.track));
      const decision = this.assigner.assign(item.embedding, (item.track[1] - item.track[0]) / 1000,
        item.track[0] / 1000, item.track[1] / 1000, item.track[2], allowCont);
      this.pauseSplitKeys.delete(this.trackKey(item.track));
      item.track[3] = decision.identity;
      assigned += 1;
    }
    this.pending = remaining;
    return assigned;
  }

  /** 仍在等语音证据的段数。 */
  pendingCount(): number {
    return this.pending.length;
  }

  /** 诊断计数：曾因没有语音证据而推迟分配的段数。 */
  deferredCount(): number {
    return this.deferred;
  }

  /** 已开出的身份数。 */
  identityCount(): number {
    return this.assigner.identityCount();
  }

  /** 诊断计数：取不到音频的段数。 */
  audioMissCount(): number {
    return this.audioMisses;
  }

  /** 诊断计数：嵌入失败的段数。 */
  embedFailureCount(): number {
    return this.embedFailures;
  }

  /** 会话结束时清空。**不要**按 120 s 公共提交周期调用，否则身份每周期重新编号。 */
  reset(): void {
    this.window.reset();
    this.assigner.reset();
    this.audioMisses = 0;
    this.embedFailures = 0;
    this.pending = [];
    this.deferred = 0;
  }
}
