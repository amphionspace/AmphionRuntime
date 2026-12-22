export type SpeakerTurnScoreState = 'waiting-target' | 'target-confirmed' | 'target-active' |
  'below' | 'pre-target' | 'departure';

export type SpeakerRangeScorer = (samples: Float32Array, startSample: number,
  endSample: number) => number | undefined;

export type SpeakerClusterScorer = (samples: Float32Array, speaker: number) => number | undefined;

const MINIMUM_SPEAKER_SCORE_MARGIN = 0.15;
// Floor an utterance must clear to be published as the target's when the streaming machine never
// confirmed it; see speakerFinalGateScore. Measured on aishell3 with a three-segment ERes2Net
// enrolment: over 1.0-2.0 s segments no other speaker reached it while the target's own score
// never fell below 0.52.
export const UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE = 0.45;
export const ARRIVAL_VALLEY_MIN_SEC = 0.25;
const MINIMUM_NON_TARGET_THRESHOLD_MARGIN = 0.05;
const SCORE_EPSILON = 0.000001;

/** Keep finish/endpoint paths from publishing a suffix that never reconfirmed the target. */
export function shouldRejectSpeakerVadFinal(enabled: boolean, rejectCurrent: boolean,
  targetConfirmed: boolean, finalTargetMatch?: boolean): boolean {
  return enabled && (rejectCurrent || (!targetConfirmed && finalTargetMatch !== true));
}

/**
 * Score an utterance has to clear to be published as the target's.
 *
 * Speaker VAD decides from its streaming windows and cannot reach any verdict before
 * winSec + hopSec of audio. After a natural pause the next speaker's first sentence becomes its
 * own, shorter utterance, which is then judged by the final score alone: on device one scored
 * 0.362 against a 0.35 threshold and was published inside the owner's transcript. An utterance
 * the streaming machine never confirmed therefore clears the measured floor as well as the
 * configured threshold. A confirmed utterance keeps the configured threshold, and a caller who
 * configures more than the floor keeps their own value.
 */
export function speakerFinalGateScore(threshold: number, targetConfirmed: boolean): number {
  return targetConfirmed ? threshold :
    Math.max(threshold, UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE);
}

/**
 * 收尾切片门（与安卓 speakerFinishSliceGateScore 同一规则）：切片只有 1.2 s，落在实测空带，一律按实测
 * 下沿判离场；本会话机主自己的确认窗已低于下沿时（跨采集路径注册，2026-12-04 安卓 VR 语料），改用
 * 该最低分再留 [FINISH_SLICE_OWNER_MARGIN]，仍不低于调用方阈值。
 */
export function speakerFinishSliceGateScore(threshold: number, lowestTargetScore?: number): number {
  const floor = UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE;
  if (lowestTargetScore === undefined || lowestTargetScore >= floor) return Math.max(threshold, floor);
  return Math.max(threshold, lowestTargetScore - FINISH_SLICE_OWNER_MARGIN);
}

/** 收尾切片门相对本会话机主最低确认窗的余量（与安卓 FINISH_SLICE_OWNER_MARGIN 相同）。 */
export const FINISH_SLICE_OWNER_MARGIN = 0.05;

/**
 * 这一句的流式"已确认"能不能把 final 门限降回调用方阈值（缺陷 #87）。
 *
 * 旁人接话时只要**一个** 1.5 s 窗擦过 0.35，流式机就判 target-confirmed，final 门限随之从
 * 实测下沿 0.45 掉回 0.35，于是 0.37~0.41 的整句分被当成机主发布。自造难样本真机实测
 * （机主注册用说话人 B，非机主是民警 A）：
 *
 * | 用例 | 非机主窗（1.5 s） | 窗 max | 整句分 | 现行 | 本规则 |
 * | --- | --- | ---: | ---: | --- | --- |
 * | 机主 → 2.5 s → 非机主 1.57 s | 0.43 0.32 0.42 0.32 0.26 | 0.43 | 0.394 | 发布 | 拒绝 |
 * | 机主 → 2.5 s → 非机主 5.04 s | 0.37 0.41 0.34 0.17 … | 0.41 | 0.366 | 发布 | 拒绝 |
 * | 机主自己各句 | 0.43~0.78 | 0.71~0.78 | 0.745~0.819 | 发布 | 发布 |
 *
 * 所以：**本会话已经发布过机主 final 之后**，流式确认必须有窗达到
 * [UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE] 才算数；只靠擦线窗确认的句子仍按未确认门限判。
 *
 * 为什么限定"已发布过机主 final 之后"：会话开头的机主短指令（约 1 秒的"OKOK"）窗分与整句分
 * 都压在 0.44 附近（缺陷 #97），那一条必须保留 0.35 这条路，否则按住说话又会无输出。代价是
 * "整场只有旁人说话"这一种会话仍可能漏出（自造 h5：窗 max 0.44、整句 0.408 发布），已记录。
 */
export function speakerStreamingConfirmCounts(targetConfirmed: boolean,
  targetPublishedInSession: boolean, bestTargetScore: number | undefined): boolean {
  if (!targetConfirmed) return false;
  if (!targetPublishedInSession) return true;
  return bestTargetScore !== undefined && bestTargetScore >= UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE;
}

/** 计算最终声纹滑窗起点序列，末尾不足一跳但超过单窗时补评贴尾窗。 */
export function speakerSlidingWindowStarts(sampleCount: number, winSamples: number,
  hopSamples: number): number[] {
  const starts: number[] = [];
  if (sampleCount < winSamples || winSamples <= 0 || hopSamples <= 0) return starts;
  let lastStart = 0;
  for (let start = 0; start + winSamples <= sampleCount; start += hopSamples) {
    starts.push(start);
    lastStart = start;
  }
  const trailingStart = sampleCount - winSamples;
  if (trailingStart > lastStart) starts.push(trailingStart);
  return starts;
}

export class SpeakerTurnSegment {
  startSample: number;
  endSample: number;
  speaker: number;

  constructor(startSample: number, endSample: number, speaker: number) {
    this.startSample = Math.max(0, Math.round(startSample));
    this.endSample = Math.max(this.startSample, Math.round(endSample));
    this.speaker = Math.round(speaker);
  }
}

export class SpeakerTurnSplit {
  cutSample: number;
  prefix: Float32Array;
  suffix: Float32Array;
  processedPrefix: Float32Array;
  processedSuffix: Float32Array;
  /** 离场切分前缀是机主（发布）；到达切分前缀是非机主（拒绝），后缀才是机主。 */
  prefixIsTarget: boolean;

  constructor(cutSample: number, prefix: Float32Array, suffix: Float32Array,
    processedPrefix?: Float32Array, processedSuffix?: Float32Array,
    prefixIsTarget: boolean = true) {
    this.cutSample = cutSample;
    this.prefix = prefix;
    this.suffix = suffix;
    this.processedPrefix = processedPrefix ?? prefix;
    this.processedSuffix = processedSuffix ?? suffix;
    this.prefixIsTarget = prefixIsTarget;
  }
}

/**
 * Owns the bounded PCM and score ledger needed to commit a clean target -> other boundary.
 *
 * A split is returned only after consecutive low speaker scores, a deterministic acoustic/token
 * candidate, and independent target-left/non-target-right verification. For a confirmed sequential
 * departure, the caller can fall back to the conservative prefix returned by resolveContainment;
 * overlap remains explicitly outside this module's contract.
 */
export class SpeakerTurnFinalizer {
  private sampleRate: number;
  private windowSamples: number;
  private hopSamples: number;
  private consecutiveBelow: number;
  private maximumSamples: number;
  private parts: Float32Array[] = [];
  private processedParts: Float32Array[] = [];
  private retainedSamples: number = 0;
  private capped: boolean = false;
  private targetSeen: boolean = false;
  private belowCount: number = 0;
  private lastTargetEndSample: number = -1;
  private firstBelowEndSample: number = -1;
  private lastObservedEndSample: number = -1;
  private departureSeen: boolean = false;
  private speechBearingLowScore: boolean = false;
  private rejectBeforeTarget: boolean = false;
  private latestScore?: number;
  private lastTargetScore?: number;
  private maxTargetScore?: number;
  private minTargetScore?: number;
  private resolutionReason: string = 'not-resolved';
  private pendingCandidatePrefixEndSample: number = -1;
  private preTargetSpeechLowHops: number = 0;
  private arrivalWindowStartSample: number = -1;
  private arrivalConfirmedEndSample: number = -1;

  constructor(sampleRate: number, windowSamples: number, hopSamples: number,
    consecutiveBelow: number, maximumSamples: number) {
    this.sampleRate = Math.max(1, Math.round(sampleRate));
    this.windowSamples = Math.max(1, Math.round(windowSamples));
    this.hopSamples = Math.max(1, Math.round(hopSamples));
    this.consecutiveBelow = Math.max(1, Math.round(consecutiveBelow));
    this.maximumSamples = Math.max(1, Math.round(maximumSamples));
  }

  accept(samples: Float32Array, processedSamples: Float32Array = samples): void {
    if (samples.length === 0) return;
    if (processedSamples.length !== samples.length) {
      throw new Error('raw and processed speaker-turn samples must have the same length');
    }
    const available = this.maximumSamples - this.retainedSamples;
    if (samples.length > available) this.capped = true;
    const retained = Math.min(samples.length, Math.max(0, available));
    if (retained > 0) {
      this.parts.push(samples.slice(0, retained));
      this.processedParts.push(processedSamples.slice(0, retained));
      this.retainedSamples += retained;
    }
  }

  /**
   * `speechWasActive` 是这一跳窗口有没有 VAD 确认的语音。
   *
   * 窗口是固定 winSec 的尾部音频，机主停口后它会被静音逐步稀释，嵌入随之失真：同一段
   * 机主语音，窗口满时打 0.545，尾部 0.93 s 静音时打 -0.072（手机 80 实测）。把这种分数
   * 当成"机主离场"的证据，就会在机主自己的句子里凑出 departure 并切一刀，把句尾切掉
   * （缺陷 #98：「那我们按顺序逐项过一遍」只发布到「逐」，且拆开了「逐项」）。
   *
   * 分数本身照常记录和上报——不省略任何窗口的评分；只有"离场"这个结论要求至少一跳低分
   * 窗口带真实语音。判据是有无语音，不是语音时长占比，短插话仍然算证据。
   */
  observeScore(endSample: number, score: number, threshold: number,
    speechWasActive: boolean = true): SpeakerTurnScoreState {
    const end = Math.max(0, Math.round(endSample));
    this.lastObservedEndSample = end;
    this.latestScore = score;
    if (score >= threshold) {
      const firstTarget = !this.targetSeen;
      if (firstTarget) {
        this.arrivalWindowStartSample = Math.max(0, end - this.windowSamples);
        this.arrivalConfirmedEndSample = end;
      }
      this.targetSeen = true;
      this.belowCount = 0;
      this.lastTargetEndSample = end;
      this.lastTargetScore = score;
      if (this.maxTargetScore === undefined || score > this.maxTargetScore) {
        this.maxTargetScore = score;
      }
      if (this.minTargetScore === undefined || score < this.minTargetScore) {
        this.minTargetScore = score;
      }
      this.firstBelowEndSample = -1;
      this.departureSeen = false;
      this.speechBearingLowScore = false;
      this.rejectBeforeTarget = false;
      return firstTarget ? 'target-confirmed' : 'target-active';
    }

    if (speechWasActive) this.speechBearingLowScore = true;
    this.belowCount += 1;
    if (!this.targetSeen) {
      if (speechWasActive) this.preTargetSpeechLowHops += 1;
      if (this.belowCount >= this.consecutiveBelow) {
        this.rejectBeforeTarget = true;
        return 'pre-target';
      }
      return 'waiting-target';
    }
    if (this.belowCount === 1) this.firstBelowEndSample = end;
    if (this.belowCount >= this.consecutiveBelow) {
      this.departureSeen = true;
      return 'departure';
    }
    return 'below';
  }

  isTargetConfirmed(): boolean { return this.targetSeen; }
  /** 本句里达到门限的窗里的最高分；从未确认过时为 undefined。见 speakerStreamingConfirmCounts。 */
  bestTargetScore(): number | undefined { return this.maxTargetScore; }
  /** 本句达到门限的窗里的最低分；收尾切片门按它下移（见 speakerFinishSliceGateScore）。 */
  lowestTargetScore(): number | undefined { return this.minTargetScore; }
  shouldRejectCurrent(): boolean { return this.rejectBeforeTarget; }
  lastScore(): number | undefined { return this.latestScore; }
  consecutiveLowScores(): number { return this.belowCount; }
  sampleCount(): number { return this.retainedSamples; }
  samples(): Float32Array { return concatFloat32(this.parts, this.retainedSamples); }
  processedSamples(): Float32Array {
    return concatFloat32(this.processedParts, this.retainedSamples);
  }
  safePrefixEndSample(): number {
    return this.lastTargetEndSample < 0 ? 0 :
      Math.max(0, this.lastTargetEndSample - this.windowSamples);
  }
  candidatePrefixEndSample(): number { return this.pendingCandidatePrefixEndSample; }
  lastResolutionReason(): string { return this.resolutionReason; }
  deferResolution(reason: string): void { this.resolutionReason = reason; }
  needsMoreContext(): boolean {
    return this.resolutionReason === 'insufficient-refine-context' ||
      this.resolutionReason === 'diarizer-loading' ||
      (this.resolutionReason.startsWith('sequential-boundary-ambiguous:') &&
        this.resolutionReason.endsWith(':insufficient-refine-context'));
  }
  /** 至少一跳低分窗口带 VAD 语音，离场才有声学依据（见 observeScore）。 */
  hasSpeechBearingLowScore(): boolean { return this.speechBearingLowScore; }
  hasPendingDeparture(): boolean {
    return this.departureSeen && this.speechBearingLowScore;
  }
  hasPendingFinishDeparture(): boolean {
    const minimumTrailingSamples = Math.max(1, Math.round(this.sampleRate * 0.4));
    return !this.departureSeen && !this.capped && this.targetSeen && this.belowCount > 0 &&
      this.speechBearingLowScore && this.lastTargetEndSample >= 0 &&
      this.retainedSamples - this.lastTargetEndSample >= minimumTrailingSamples;
  }
  hasFinishDiarizationCandidate(): boolean {
    return !this.capped && this.targetSeen && this.lastTargetScore !== undefined;
  }

  /**
   * 到达侧切分（与安卓 resolveArrival 同一规则）：目标刚被确认且此前存在带语音低分窗口（或刚从
   * pre_target 被拒句延续而来），把确认前停顿前的他人前缀切掉拒绝、只重放机主后缀。
   */
  resolveArrival(minimumPrefixSpeechSamples: number,
    minimumUnalignedPrefixSpeechSamples: number = minimumPrefixSpeechSamples,
    allowZeroLowHopCarryover: boolean = false): SpeakerTurnSplit | undefined {
    this.resolutionReason = 'arrival-not-ready';
    if (!this.targetSeen || this.capped || this.arrivalWindowStartSample < 0) {
      if (this.capped) this.resolutionReason = 'arrival-buffer-capped';
      return undefined;
    }
    const zeroHopCarryover = this.preTargetSpeechLowHops <= 0 && allowZeroLowHopCarryover;
    if (this.preTargetSpeechLowHops <= 0 && !allowZeroLowHopCarryover) {
      return undefined;
    }
    const windowStart = this.arrivalWindowStartSample;
    const all = concatFloat32(this.parts, this.retainedSamples);
    const frameSamples = Math.max(1, Math.round(this.sampleRate / 50));
    if (zeroHopCarryover) {
      const initialEnd = Math.min(all.length, frameSamples * 8);
      if (this.speechSamplesEstimate(all, 0, initialEnd) < frameSamples * 4) {
        this.resolutionReason = 'arrival-zero-hop-silent-head';
        return undefined;
      }
    }
    const searchStart = Math.max(0, windowStart - this.hopSamples);
    const searchEnd = Math.min(
      this.retainedSamples,
      Math.max(this.arrivalConfirmedEndSample, windowStart + this.windowSamples));
    let valley = this.lastQuietRun(
      all, 0, searchEnd, frameSamples, Math.round(this.sampleRate * ARRIVAL_VALLEY_MIN_SEC),
      searchStart);
    const confirmLeadSamples = Math.round(this.sampleRate * 0.35);
    if (valley !== undefined && this.arrivalConfirmedEndSample > valley[1] &&
      this.speechSamplesEstimate(all, valley[1], this.arrivalConfirmedEndSample) < confirmLeadSamples) {
      const earlierValley = this.lastQuietRun(
        all, 0, valley[0], frameSamples, Math.round(this.sampleRate * ARRIVAL_VALLEY_MIN_SEC),
        searchStart);
      if (earlierValley !== undefined &&
        this.speechSamplesEstimate(all, earlierValley[1], this.arrivalConfirmedEndSample) >= confirmLeadSamples) {
        valley = earlierValley;
      }
    }
    let cutSample = -1;
    let speech = 0;
    let minimumSpeech = minimumPrefixSpeechSamples;
    let how = 'valley';
    if (valley !== undefined && valley[1] > 0 && valley[1] < this.retainedSamples) {
      const quietSpan = valley[1] - valley[0];
      const preRoll = Math.min(Math.floor(quietSpan / 3), Math.round(this.sampleRate * 0.08));
      cutSample = valley[1] - preRoll;
      speech = this.speechSamplesEstimate(all, 0, valley[0]);
      if (zeroHopCarryover) {
        minimumSpeech = Math.min(minimumPrefixSpeechSamples, Math.round(this.sampleRate * 0.20));
      }
      if (this.speechSamplesEstimate(all, cutSample, all.length) < Math.round(this.sampleRate * 0.20)) {
        this.resolutionReason = 'arrival-suffix-speech-too-short';
        return undefined;
      }
      how = 'valley';
    } else if (this.preTargetSpeechLowHops > 0 && windowStart > 0 && windowStart < this.retainedSamples) {
      cutSample = windowStart;
      speech = this.speechSamplesEstimate(all, 0, windowStart);
      minimumSpeech = minimumUnalignedPrefixSpeechSamples;
      how = 'window-start';
    } else {
      this.resolutionReason = `arrival-no-safe-prefix:${windowStart}`;
      return undefined;
    }
    if (speech < minimumSpeech) {
      this.resolutionReason = `arrival-prefix-speech-too-short:${how}:${speech}`;
      return undefined;
    }
    const processed = this.processedSamples();
    this.resolutionReason = `arrival-safe-prefix:${how}:${cutSample}:speech=${speech}`;
    return new SpeakerTurnSplit(
      cutSample, all.slice(0, cutSample), all.slice(cutSample),
      processed.slice(0, cutSample), processed.slice(cutSample), false);
  }

  private lastQuietRun(samples: Float32Array, start: number, end: number,
    frameSamples: number, minimumRunSamples: number,
    endAfter: number = start): number[] | undefined {
    let referenceRms = 0;
    const frames: number[] = [];
    for (let offset = start; offset + frameSamples <= end; offset += frameSamples) {
      const rms = rangeRms(samples, offset, offset + frameSamples);
      frames.push(rms);
      referenceRms = Math.max(referenceRms, rms);
    }
    if (frames.length === 0 || referenceRms <= 0) return undefined;
    const quietThreshold = Math.min(0.01, referenceRms * 0.15);
    const minimumQuietFrames = Math.max(1, Math.ceil(minimumRunSamples / frameSamples));
    let runStart = -1;
    let last: number[] | undefined;
    for (let index = 0; index <= frames.length; index++) {
      const quiet = index < frames.length && frames[index] <= quietThreshold;
      if (quiet && runStart < 0) runStart = index;
      if (quiet) continue;
      if (runStart >= 0 && index - runStart >= minimumQuietFrames) {
        const runEnd = Math.min(end, start + index * frameSamples);
        if (runEnd > endAfter) last = [start + runStart * frameSamples, runEnd];
      }
      runStart = -1;
    }
    return last;
  }

  private speechSamplesEstimate(samples: Float32Array, start: number, end: number): number {
    const frameSamples = Math.max(1, Math.floor(this.sampleRate / 50));
    let referenceRms = 0;
    const frames: number[] = [];
    for (let offset = start; offset + frameSamples <= end; offset += frameSamples) {
      const rms = rangeRms(samples, offset, offset + frameSamples);
      frames.push(rms);
      referenceRms = Math.max(referenceRms, rms);
    }
    if (frames.length === 0 || referenceRms <= 0) return 0;
    const quietThreshold = Math.min(0.01, referenceRms * 0.15);
    let count = 0;
    for (let index = 0; index < frames.length; index++) {
      if (frames[index] > quietThreshold) count += 1;
    }
    return count * frameSamples;
  }

  /**
   * 收尾切片判离场（与安卓 observeFinishSlice 相同）。旁人只接 1~2 s 时，流式窗口被机主尾音稀释，
   * 凑不出两跳低分；收尾时调用方对最后一段语音的短切片打分，低于门限即按离场处理，
   * 之后与流式离场一样在收尾定位切点，定不出再退保守前缀。切片对齐到语音，本身就是带语音的低分证据。
   */
  observeFinishSlice(score: number, threshold: number): boolean {
    if (!this.targetSeen || this.departureSeen || this.capped || this.lastTargetEndSample < 0) return false;
    if (score >= threshold) return false;
    this.latestScore = score;
    if (this.belowCount < 1) this.belowCount = 1;
    if (this.firstBelowEndSample < 0) this.firstBelowEndSample = this.retainedSamples;
    this.speechBearingLowScore = true;
    this.departureSeen = true;
    this.resolutionReason = 'finish-slice-departure';
    return true;
  }

  /**
   * Keep only PCM that predates the last target-positive scoring window.
   *
   * A positive window proves that the target was present somewhere in that window, but it cannot
   * prove that a following speaker did not enter before the window ended. Its start is therefore
   * the latest conservative cut when a confirmed sequential departure has no precise boundary.
   */
  resolveContainment(): SpeakerTurnSplit | undefined {
    this.resolutionReason = 'containment-not-ready';
    if (!this.departureSeen || this.capped || this.lastTargetEndSample < 0) {
      if (this.capped) this.resolutionReason = 'containment-buffer-capped';
      return undefined;
    }
    const cutSample = this.safePrefixEndSample();
    if (cutSample <= 0 || cutSample >= this.retainedSamples) {
      this.resolutionReason = `containment-no-safe-prefix:${cutSample}`;
      return undefined;
    }
    const all = concatFloat32(this.parts, this.retainedSamples);
    const processed = this.processedSamples();
    this.resolutionReason = `containment-safe-prefix:${cutSample}`;
    return new SpeakerTurnSplit(cutSample, all.slice(0, cutSample), all.slice(cutSample),
      processed.slice(0, cutSample), processed.slice(cutSample));
  }

  resolve(tokenTimestampsSec: number[], threshold: number,
    scoreRange: SpeakerRangeScorer, boundaryHintsSamples: number[] = [],
    atFinish: boolean = false): SpeakerTurnSplit | undefined {
    this.resolutionReason = 'not-ready';
    this.pendingCandidatePrefixEndSample = -1;
    if (!this.departureSeen || this.firstBelowEndSample < 0 ||
      this.lastTargetEndSample < 0) return undefined;
    if (this.capped) {
      this.resolutionReason = 'buffer-capped';
      return undefined;
    }
    const all = concatFloat32(this.parts, this.retainedSamples);
    // Window scores locate a transition interval, not an instant. The boundary can be anywhere
    // inside the last target-positive window and must precede the first low-score deadline.
    const searchStart = Math.max(0, this.lastTargetEndSample - this.windowSamples);
    const searchEnd = Math.min(all.length, this.firstBelowEndSample);
    if (searchEnd <= searchStart) {
      this.resolutionReason = 'invalid-search-range';
      return undefined;
    }

    const frameSamples = Math.max(1, Math.round(this.sampleRate / 50));
    const refineSamples = this.windowSamples;
    const rightMinSamples = atFinish ?
      Math.min(refineSamples, Math.max(frameSamples, Math.round(this.sampleRate * 0.50))) :
      refineSamples;
    const candidates: number[] = [];
    let candidateLackedContext = false;
    let strongCandidateLackedRightContext = false;
    const addCandidate = (sample: number, strong: boolean = false): void => {
      const candidate = Math.round(sample);
      if (candidate < searchStart || candidate > searchEnd ||
        candidate <= 0 || candidate >= all.length || candidates.indexOf(candidate) >= 0) return;
      if (candidate < refineSamples || all.length - candidate < rightMinSamples) {
        candidateLackedContext = true;
        if (strong && all.length - candidate < refineSamples) {
          strongCandidateLackedRightContext = true;
        }
        return;
      }
      candidates.push(candidate);
    };
    for (let index = 0; index < boundaryHintsSamples.length; index++) {
      addCandidate(boundaryHintsSamples[index], true);
    }
    const hintedCandidateCount = candidates.length;
    const quietRun = this.findQuietRun(all, searchStart, searchEnd, frameSamples);
    let quietBandStart = -1;
    let quietBandEnd = -1;
    if (quietRun !== undefined) {
      const quietSpan = quietRun[1] - quietRun[0];
      const quietMarginCut = Math.min(
        quietRun[1],
        quietRun[0] + Math.min(Math.floor(quietSpan / 2), Math.round(this.sampleRate * 0.20)));
      quietBandStart = quietRun[0] + Math.min(Math.floor(quietSpan / 2), Math.round(this.sampleRate * 0.12));
      quietBandEnd = quietRun[1];
      addCandidate(quietMarginCut);
      addCandidate(this.alignAfterQuietRun(
        quietRun[0], quietRun[1], tokenTimestampsSec, frameSamples, all.length));
    }
    const preferredCandidateCount = candidates.length;
    const tokenCandidates: number[] = [];
    for (let index = 0; index < tokenTimestampsSec.length; index++) {
      const beforeTokens = candidates.length;
      addCandidate(tokenTimestampsSec[index] * this.sampleRate, true);
      if (candidates.length > beforeTokens) tokenCandidates.push(candidates[candidates.length - 1]);
    }
    addCandidate(this.firstBelowEndSample - Math.round(this.windowSamples / 2));
    const coarseStep = Math.max(frameSamples, Math.round(this.hopSamples / 2));
    for (let candidate = searchStart; candidate <= searchEnd; candidate += coarseStep) {
      addCandidate(candidate);
    }
    addCandidate(searchEnd);
    // A diarization/token hint is stronger than the coarse acoustic grid. If its right verification
    // window is still being recorded, wait for that evidence rather than committing an earlier weak
    // candidate that can truncate the target speaker's last phone.
    // 流式时右侧上下文可能还在路上，值得等；收尾时不会再有音频，继续等只会退回保守切点，
    // 把机主整句截短，所以这里跳过等待，用已有候选继续定位。
    if (strongCandidateLackedRightContext && !atFinish) {
      this.resolutionReason = 'insufficient-refine-context';
      return undefined;
    }
    if (candidates.length === 0) {
      this.resolutionReason = candidateLackedContext ?
        'insufficient-refine-context' : 'no-boundary-candidates';
      return undefined;
    }

    // Speaker embedding inference is synchronous on Harmony. Scoring every grid point can block
    // the app lane long enough for the carrier to be killed. Diarization segment boundaries are
    // the strongest hints even when clustering collapses both voices to one label; otherwise rank
    // the cheap acoustic/token candidates by sustained left/right waveform contrast. Verify at
    // most two candidates with the real target-speaker model, bounding this path to four inferences.
    const contrastIndex = buildTransitionContrastIndex(
      all, Math.max(0, searchStart - refineSamples), Math.min(all.length, searchEnd + refineSamples));
    const hinted = candidates.slice(0, hintedCandidateCount);
    const hintedContrast = new Map<number, number>();
    for (let index = 0; index < hinted.length; index++) {
      const candidate = hinted[index];
      hintedContrast.set(candidate, contrastIndex.contrast(candidate, refineSamples));
    }
    hinted.sort((left: number, right: number): number =>
      (hintedContrast.get(right) ?? 0) - (hintedContrast.get(left) ?? 0));
    const preferred = candidates.slice(hintedCandidateCount, preferredCandidateCount);
    const acoustic = candidates.slice(preferredCandidateCount);
    const acousticContrast = new Map<number, number>();
    for (let index = 0; index < acoustic.length; index++) {
      const candidate = acoustic[index];
      acousticContrast.set(candidate, contrastIndex.contrast(candidate, refineSamples));
    }
    acoustic.sort((left: number, right: number): number =>
      (acousticContrast.get(right) ?? 0) - (acousticContrast.get(left) ?? 0));
    // 静音间隙候选优先进入前 4 个校验，避免被字中 token 候选挤出，再补 token 与能量对比候选。
    const center = (searchStart + searchEnd) / 2;
    const tokenRanked = Array.from(new Set<number>(tokenCandidates))
      .sort((left: number, right: number): number =>
        Math.abs(left - center) - Math.abs(right - center));
    const ranked: number[] = [];
    const pushUnique = (items: number[]): void => {
      for (let index = 0; index < items.length; index++) {
        if (ranked.indexOf(items[index]) < 0) ranked.push(items[index]);
      }
    };
    pushUnique(hinted.slice(0, 1));
    pushUnique(preferred.slice(0, 2));
    pushUnique(tokenRanked.slice(0, 2));
    pushUnique(acoustic);
    const maximumScoredCandidates = 4;

    let bestCandidate = -1;
    let bestInQuiet = false;
    let bestLeft = -Infinity;
    let bestRight = Infinity;
    let bestMargin = -Infinity;
    const evaluate = (candidate: number): void => {
      const leftStart = candidate - refineSamples;
      const rightEnd = Math.min(all.length, candidate + refineSamples);
      const leftScore = scoreRange(all.slice(leftStart, candidate), leftStart, candidate);
      const rightScore = scoreRange(all.slice(candidate, rightEnd), candidate, rightEnd);
      if (leftScore === undefined || rightScore === undefined ||
        leftScore < threshold || rightScore >= threshold ||
        leftScore - rightScore < MINIMUM_SPEAKER_SCORE_MARGIN ||
        rightScore > threshold - MINIMUM_NON_TARGET_THRESHOLD_MARGIN + SCORE_EPSILON) return;
      const inQuiet = quietBandStart >= 0 && candidate >= quietBandStart && candidate <= quietBandEnd;
      const margin = leftScore - rightScore;
      const beats = (inQuiet && !bestInQuiet) ||
        (inQuiet === bestInQuiet && (margin > bestMargin || (margin === bestMargin && candidate > bestCandidate)));
      if (beats) {
        bestCandidate = candidate;
        bestInQuiet = inQuiet;
        bestLeft = leftScore;
        bestRight = rightScore;
        bestMargin = margin;
      }
    };
    const scoredCandidateCount = Math.min(maximumScoredCandidates, ranked.length);
    if (scoredCandidateCount > 0) {
      this.pendingCandidatePrefixEndSample = Math.min(
        ...ranked.slice(0, scoredCandidateCount));
    }
    for (let index = 0; index < scoredCandidateCount; index++) {
      evaluate(ranked[index]);
    }
    if (bestCandidate <= 0) {
      this.resolutionReason = `no-verified-boundary:scored=${scoredCandidateCount},` +
        `candidates=${candidates.length}`;
      return undefined;
    }

    this.resolutionReason = `split:candidate=${bestCandidate},left=${bestLeft.toFixed(3)},` +
      `right=${bestRight.toFixed(3)},margin=${bestMargin.toFixed(3)}`;
    const processed = this.processedSamples();
    return new SpeakerTurnSplit(
      bestCandidate, all.slice(0, bestCandidate), all.slice(bestCandidate),
      processed.slice(0, bestCandidate), processed.slice(bestCandidate));
  }

  /** Resolve the last stable, non-overlapping target -> other turn reported by diarization. */
  resolveDiarized(segments: SpeakerTurnSegment[], threshold: number,
    scoreCluster: SpeakerClusterScorer,
    requireRefinedContiguousBoundary: boolean = false): SpeakerTurnSplit | undefined {
    return this.resolveDiarizedInternal(
      segments, threshold, scoreCluster, false, requireRefinedContiguousBoundary);
  }

  /** Resolve a high-confidence target -> other turn when finish arrives before a second low score. */
  resolveDiarizedAtFinish(segments: SpeakerTurnSegment[], threshold: number,
    scoreCluster: SpeakerClusterScorer,
    requireRefinedContiguousBoundary: boolean = false): SpeakerTurnSplit | undefined {
    return this.resolveDiarizedInternal(
      segments, threshold, scoreCluster, true, requireRefinedContiguousBoundary);
  }

  private resolveDiarizedInternal(segments: SpeakerTurnSegment[], threshold: number,
    scoreCluster: SpeakerClusterScorer, atFinish: boolean,
    requireRefinedContiguousBoundary: boolean): SpeakerTurnSplit | undefined {
    this.resolutionReason = atFinish ? 'diarization-finish-not-ready' : 'diarization-not-ready';
    if ((!this.departureSeen && !atFinish) ||
      (atFinish && !this.hasFinishDiarizationCandidate()) || this.capped) {
      if (this.capped) this.resolutionReason = 'buffer-capped';
      return undefined;
    }
    const all = concatFloat32(this.parts, this.retainedSamples);
    const minimumStableSamples = Math.max(1, Math.round(this.sampleRate * (atFinish ? 0.3 : 0.2)));
    const stable = segments
      .map((segment: SpeakerTurnSegment): SpeakerTurnSegment => new SpeakerTurnSegment(
        Math.min(all.length, segment.startSample),
        Math.min(all.length, segment.endSample),
        segment.speaker))
      .filter((segment: SpeakerTurnSegment): boolean =>
        segment.endSample - segment.startSample >= minimumStableSamples)
      .sort((a: SpeakerTurnSegment, b: SpeakerTurnSegment): number =>
        a.startSample - b.startSample || a.endSample - b.endSample);
    if (stable.length < 2) {
      this.resolutionReason = 'diarization-insufficient-segments';
      return undefined;
    }
    for (let index = 1; index < stable.length; index++) {
      if (stable[index].speaker !== stable[index - 1].speaker &&
        stable[index].startSample < stable[index - 1].endSample) {
        this.resolutionReason = 'unsupported-overlap';
        return undefined;
      }
    }

    const speakerIds: number[] = [];
    for (let index = 0; index < stable.length; index++) {
      if (speakerIds.indexOf(stable[index].speaker) < 0) speakerIds.push(stable[index].speaker);
    }
    if (speakerIds.length !== 2) {
      this.resolutionReason = `diarization-speaker-count:${speakerIds.length}`;
      return undefined;
    }
    const turnSpeakers: number[] = [];
    for (let index = 0; index < stable.length; index++) {
      const speaker = stable[index].speaker;
      if (turnSpeakers.length === 0 || turnSpeakers[turnSpeakers.length - 1] !== speaker) {
        turnSpeakers.push(speaker);
      }
    }
    if (turnSpeakers.length !== 2) {
      const resolver = atFinish ? 'diarization-finish-turn-order' : 'diarization-turn-order';
      this.resolutionReason = `${resolver}:${turnSpeakers.join('-')}`;
      return undefined;
    }
    const scores: Map<number, number> = new Map<number, number>();
    let targetSpeaker = -1;
    let otherSpeaker = -1;
    if (atFinish) {
      targetSpeaker = turnSpeakers[0];
      otherSpeaker = turnSpeakers[1];
      const targetScore = this.lastTargetScore;
      const otherSamples = concatSpeakerSegments(all, stable, otherSpeaker);
      const otherScore = scoreCluster(otherSamples, otherSpeaker);
      if (targetScore === undefined || otherScore === undefined) {
        this.resolutionReason = 'diarization-finish-score-unavailable';
        return undefined;
      }
      scores.set(targetSpeaker, targetScore);
      scores.set(otherSpeaker, otherScore);
    } else {
      for (let index = 0; index < speakerIds.length; index++) {
        const speaker = speakerIds[index];
        const score = scoreCluster(concatSpeakerSegments(all, stable, speaker), speaker);
        if (score === undefined) {
          this.resolutionReason = `diarization-score-unavailable:${speaker}`;
          return undefined;
        }
        scores.set(speaker, score);
      }
      const targetIds = speakerIds.filter((speaker: number): boolean =>
        (scores.get(speaker) ?? -1) >= threshold);
      if (targetIds.length !== 1) {
        this.resolutionReason = `diarization-target-count:${targetIds.length}`;
        return undefined;
      }
      targetSpeaker = targetIds[0];
      otherSpeaker = speakerIds.find(
        (speaker: number): boolean => speaker !== targetSpeaker) ?? -1;
      if (turnSpeakers[0] !== targetSpeaker || turnSpeakers[1] !== otherSpeaker) {
        this.resolutionReason = `diarization-turn-direction:${turnSpeakers.join('-')}:` +
          `target=${targetSpeaker}`;
        return undefined;
      }
    }
    const targetScore = scores.get(targetSpeaker);
    const otherScore = scores.get(otherSpeaker);
    if (targetScore === undefined || otherScore === undefined ||
      targetScore - otherScore < MINIMUM_SPEAKER_SCORE_MARGIN ||
      otherScore > threshold - MINIMUM_NON_TARGET_THRESHOLD_MARGIN + SCORE_EPSILON) {
      const resolver = atFinish ? 'diarization-finish-score-margin' : 'diarization-score-margin';
      this.resolutionReason = `${resolver}:left=${(targetScore ?? -1).toFixed(3)},` +
        `right=${(otherScore ?? -1).toFixed(3)},threshold=${threshold.toFixed(3)}`;
      return undefined;
    }
    let candidate = -1;
    let candidateLeftEnd = -1;
    let candidateGapSamples = 0;
    for (let index = 1; index < stable.length; index++) {
      const left = stable[index - 1];
      const right = stable[index];
      if (left.speaker === targetSpeaker && right.speaker !== targetSpeaker) {
        candidate = right.startSample;
        candidateLeftEnd = left.endSample;
        candidateGapSamples = Math.max(0, right.startSample - left.endSample);
        if (atFinish) break;
      }
    }
    if (candidate <= 0 || candidate >= all.length) {
      this.resolutionReason = 'diarization-no-sequential-departure';
      return undefined;
    }
    // A score describes a whole trailing window, not its end instant. A real change may be anywhere
    // inside the last target-positive window; a diarized boundary before that window contradicts
    // the independent target evidence and must not truncate the target prefix.
    const transitionStart = Math.max(0, this.lastTargetEndSample - this.windowSamples);
    const transitionEnd = Math.min(all.length, this.lastTargetEndSample);
    const afterTransition = !atFinish && candidate > transitionEnd;
    if (transitionEnd <= transitionStart || candidate < transitionStart || afterTransition) {
      const direction = candidate < transitionStart ? 'before' : 'after';
      this.resolutionReason = `diarization-boundary-${direction}-score-transition:` +
        `${candidate}:not-in:${transitionStart}-${transitionEnd}`;
      return undefined;
    }
    const maximumTrustedGapSamples = Math.max(1, Math.round(this.sampleRate * 0.08));
    if (requireRefinedContiguousBoundary && candidateGapSamples < maximumTrustedGapSamples) {
      this.resolutionReason = `diarization-contiguous-boundary:${candidate}`;
      return undefined;
    }
    // pyannote 边界按 270 样本步长输出，不看 ASR 字间隙；在附近 ±0.35 s 内对齐到真实静音能量谷，
    // 保留左句末尾词同时避免零额外推理开销。
    const frameSamples = Math.max(1, Math.round(this.sampleRate / 50));
    const refineRadius = Math.round(this.sampleRate * 0.35);
    const snapStart = Math.max(transitionStart, Math.min(candidateLeftEnd, candidate) - refineRadius);
    const snapLimit = atFinish ? all.length :
      Math.min(all.length, this.firstBelowEndSample > 0 ? this.firstBelowEndSample : transitionEnd);
    const snapEnd = Math.min(snapLimit, Math.max(candidate, candidateLeftEnd) + refineRadius);
    const quietRun = this.findQuietRun(all, snapStart, snapEnd, frameSamples);
    if (quietRun !== undefined) {
      const quietSpan = quietRun[1] - quietRun[0];
      const quietMarginCut = Math.min(
        quietRun[1],
        quietRun[0] + Math.min(Math.floor(quietSpan / 2), Math.round(this.sampleRate * 0.20)));
      if (quietMarginCut > 0 && quietMarginCut < all.length) {
        candidate = quietMarginCut;
      }
    }
    const resolver = atFinish ? 'diarization-finish-split' : 'diarization-split';
    this.resolutionReason = `${resolver}:left=${(scores.get(targetSpeaker) ?? -1).toFixed(3)},` +
      `right=${(scores.get(otherSpeaker) ?? -1).toFixed(3)},candidate=${candidate}`;
    const processed = this.processedSamples();
    return new SpeakerTurnSplit(candidate, all.slice(0, candidate), all.slice(candidate),
      processed.slice(0, candidate), processed.slice(candidate));
  }

  reset(): void {
    this.parts = [];
    this.processedParts = [];
    this.retainedSamples = 0;
    this.capped = false;
    this.targetSeen = false;
    this.belowCount = 0;
    this.lastTargetEndSample = -1;
    this.firstBelowEndSample = -1;
    this.lastObservedEndSample = -1;
    this.departureSeen = false;
    this.speechBearingLowScore = false;
    this.rejectBeforeTarget = false;
    this.latestScore = undefined;
    this.lastTargetScore = undefined;
    this.maxTargetScore = undefined;
    this.minTargetScore = undefined;
    this.resolutionReason = 'not-resolved';
    this.pendingCandidatePrefixEndSample = -1;
    this.preTargetSpeechLowHops = 0;
    this.arrivalWindowStartSample = -1;
    this.arrivalConfirmedEndSample = -1;
  }

  private findQuietRun(samples: Float32Array, start: number, end: number,
    frameSamples: number): number[] | undefined {
    let referenceRms = 0;
    const frames: number[] = [];
    for (let offset = start; offset + frameSamples <= end; offset += frameSamples) {
      const rms = rangeRms(samples, offset, offset + frameSamples);
      frames.push(rms);
      referenceRms = Math.max(referenceRms, rms);
    }
    if (frames.length === 0 || referenceRms <= 0) return undefined;
    const quietThreshold = Math.min(0.01, referenceRms * 0.15);
    const minimumQuietFrames = Math.max(1, Math.ceil(this.sampleRate * 0.08 / frameSamples));
    let runStart = -1;
    let bestStart = -1;
    let bestEnd = -1;
    for (let index = 0; index <= frames.length; index++) {
      const quiet = index < frames.length && frames[index] <= quietThreshold;
      if (quiet && runStart < 0) runStart = index;
      if (quiet) continue;
      if (runStart >= 0 && index - runStart >= minimumQuietFrames) {
        const candidateStart = start + runStart * frameSamples;
        const candidateEnd = Math.min(end, start + index * frameSamples);
        if (candidateEnd - candidateStart > bestEnd - bestStart) {
          bestStart = candidateStart;
          bestEnd = candidateEnd;
        }
      }
      runStart = -1;
    }
    return bestStart >= 0 ? [bestStart, bestEnd] : undefined;
  }

  private alignAfterQuietRun(start: number, end: number, tokenTimestampsSec: number[],
    frameSamples: number, totalSamples: number): number {
    const latestAligned = Math.min(totalSamples - 1, end + frameSamples * 2);
    const tokens = tokenTimestampsSec.map((timestamp: number): number =>
      Math.round(timestamp * this.sampleRate));
    for (let index = 0; index < tokens.length; index++) {
      if (tokens[index] >= start && tokens[index] <= latestAligned) return tokens[index];
    }
    return end;
  }

  private transitionContrast(samples: Float32Array, candidate: number, span: number): number {
    const leftStart = Math.max(0, candidate - span);
    const rightEnd = Math.min(samples.length, candidate + span);
    const leftRms = rangeRms(samples, leftStart, candidate);
    const rightRms = rangeRms(samples, candidate, rightEnd);
    const rmsContrast = Math.abs(Math.log((leftRms + 1e-6) / (rightRms + 1e-6)));
    const leftZcr = rangeZeroCrossingRate(samples, leftStart, candidate);
    const rightZcr = rangeZeroCrossingRate(samples, candidate, rightEnd);
    return rmsContrast + Math.abs(leftZcr - rightZcr);
  }

  private scoreChangeTokenBoundary(tokenTimestampsSec: number[], searchStart: number,
    searchEnd: number): number {
    const estimate = Math.max(searchStart, Math.min(searchEnd,
      this.firstBelowEndSample - Math.round(this.windowSamples / 2)));
    const latest = Math.min(searchEnd + this.hopSamples, this.retainedSamples - 1);
    const tokens = tokenTimestampsSec.map((timestamp: number): number =>
      Math.round(timestamp * this.sampleRate));
    for (let index = 0; index < tokens.length; index++) {
      if (tokens[index] >= estimate && tokens[index] <= latest) return tokens[index];
    }
    return -1;
  }
}

function rangeRms(samples: Float32Array, start: number, end: number): number {
  let squareSum = 0;
  for (let index = start; index < end; index++) squareSum += samples[index] * samples[index];
  return end > start ? Math.sqrt(squareSum / (end - start)) : 0;
}

function rangeZeroCrossingRate(samples: Float32Array, start: number, end: number): number {
  if (end - start < 2) return 0;
  let crossings = 0;
  for (let index = start + 1; index < end; index++) {
    if ((samples[index - 1] < 0 && samples[index] >= 0) ||
      (samples[index - 1] >= 0 && samples[index] < 0)) crossings += 1;
  }
  return crossings / (end - start - 1);
}

class TransitionContrastIndex {
  private readonly base: number;
  private readonly limit: number;
  private readonly sqPrefix: Float64Array;
  private readonly zcrPrefix: Int32Array;

  constructor(base: number, limit: number, sqPrefix: Float64Array, zcrPrefix: Int32Array) {
    this.base = base;
    this.limit = limit;
    this.sqPrefix = sqPrefix;
    this.zcrPrefix = zcrPrefix;
  }

  contrast(candidate: number, span: number): number {
    const leftStart = Math.max(this.base, candidate - span);
    const rightEnd = Math.min(this.limit, candidate + span);
    const leftRms = this.rms(leftStart, candidate);
    const rightRms = this.rms(candidate, rightEnd);
    const rawRmsContrast = Math.abs(Math.log((leftRms + 1e-6) / (rightRms + 1e-6)));
    const rmsContrast = rawRmsContrast < 1e-9 ? 0 : rawRmsContrast;
    const leftZcr = this.zcr(leftStart, candidate);
    const rightZcr = this.zcr(candidate, rightEnd);
    return rmsContrast + Math.abs(leftZcr - rightZcr);
  }

  private rms(start: number, end: number): number {
    if (end <= start) return 0;
    const sum = this.sqPrefix[end - this.base] - this.sqPrefix[start - this.base];
    return Math.sqrt(Math.max(0, sum) / (end - start));
  }

  private zcr(start: number, end: number): number {
    if (end - start < 2) return 0;
    const crossings = this.zcrPrefix[end - this.base] - this.zcrPrefix[start + 1 - this.base];
    return crossings / (end - start - 1);
  }
}

function buildTransitionContrastIndex(samples: Float32Array, base: number,
  limit: number): TransitionContrastIndex {
  const safeBase = Math.max(0, Math.min(samples.length, base));
  const safeLimit = Math.max(safeBase, Math.min(samples.length, limit));
  const length = safeLimit - safeBase;
  const sqPrefix = new Float64Array(length + 1);
  const zcrPrefix = new Int32Array(length + 1);
  for (let i = 0; i < length; i++) {
    const v = samples[safeBase + i];
    sqPrefix[i + 1] = sqPrefix[i] + v * v;
    if (i > 0) {
      const prev = samples[safeBase + i - 1];
      const crossed = (prev < 0 && v >= 0) || (prev >= 0 && v < 0) ? 1 : 0;
      zcrPrefix[i + 1] = zcrPrefix[i] + crossed;
    }
  }
  return new TransitionContrastIndex(safeBase, safeLimit, sqPrefix, zcrPrefix);
}

function concatFloat32(parts: Float32Array[], total: number): Float32Array {
  const output = new Float32Array(total);
  let offset = 0;
  for (let index = 0; index < parts.length; index++) {
    output.set(parts[index], offset);
    offset += parts[index].length;
  }
  return output;
}

function concatSpeakerSegments(samples: Float32Array, segments: SpeakerTurnSegment[],
  speaker: number): Float32Array {
  let total = 0;
  for (let index = 0; index < segments.length; index++) {
    if (segments[index].speaker === speaker) {
      total += segments[index].endSample - segments[index].startSample;
    }
  }
  const output = new Float32Array(total);
  let offset = 0;
  for (let index = 0; index < segments.length; index++) {
    const segment = segments[index];
    if (segment.speaker !== speaker) continue;
    const part = samples.slice(segment.startSample, segment.endSample);
    output.set(part, offset);
    offset += part.length;
  }
  return output;
}
