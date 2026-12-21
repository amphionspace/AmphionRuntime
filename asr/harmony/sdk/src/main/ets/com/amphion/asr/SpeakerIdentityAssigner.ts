/**
 * 按到达顺序给发言段分配说话人身份：声纹嵌入 + 增量质心。
 *
 * 为什么需要它：Sortformer 的四个槽位在"三人依次讲话"这类排列上会把不同的人并成一个
 * （主机实测 10 组只有 4 组正确，真机同口径 10/10 复现），而且是高置信度误并
 * （第 2 人在本该属于它的槽位上最大概率仅 0.030），调阈值、延长发言、全上下文重跑都无效。
 * 声纹嵌入在同一批材料上可分（同人最小 0.535、异人最大 0.338，余量 0.197），所以这里让
 * Sortformer 只管"何时有人说话"，身份改由嵌入决定。
 *
 * 本文件是**纯算术**：不读音频、不碰模型，嵌入由调用方给。与安卓
 * `SpeakerIdentityAssigner.kt` 逐条镜像，常量必须一致；门禁见
 * `asr/tools/tests/test_harmony_speaker_identity_assigner.py`（用 node 执行本文件）。
 * 主机评测与定参见 `asr/tools/speaker/20_eval_campplus_identity_hybrid.py`。
 */

/**
 * 并入已有身份所需的最小余弦相似度。
 *
 * 定在 0.50 的依据（两套数据同时满足）：
 * - 客户 4 条现网录音：0.35~0.50 都是 34/34，0.55 起掉到 32/34，所以 0.50 是其平台上沿。
 * - 25 位真实会议说话人、300 个真实发言片段（AliMeeting）：同人误拆 0.48% /
 *   异人误并 0.34%，合计错误率 0.346%；而 0.45 是 0.12% / 1.25%，合计 1.211%。
 *   0.45 的错误里误并占 3.7 倍，而**误并才是用户看到的"角色归属错乱"**；0.50 把两类
 *   错误拉平，合计降 3.5 倍。
 * 0.55 的合计错误率更低（0.176%），但同人误拆跳到 2.73%，且客户数据掉到 32/34，故排除。
 *
 * 注意不要用录音棚朗读语料（如 AISHELL-3）定这个参数：该语料会压缩说话人间的声学差异，
 * 同等相似度下的混淆率与真实会议差约 300 倍，见 docs/speaker/DIARIZATION_SCENARIO_EVAL_20261103.md。
 */
export const IDENTITY_MERGE_THRESHOLD: number = 0.50;

/**
 * 允许开新身份的上限：与最相近身份的余弦低于此值才认为确实换人。
 * 落在 [IDENTITY_DISTINCT_FLOOR, IDENTITY_MERGE_THRESHOLD) 的段并入最相近身份，
 * 避免同一说话人被拆成多个身份（缺陷 #77：单人听写没有"角色1"）。
 * 与 Android `SpeakerIdentityAssigner.DISTINCT_IDENTITY_FLOOR` 同值。
 */
export const IDENTITY_DISTINCT_FLOOR: number = 0.40;
/**
 * 同人并入带要求的时间重叠占比：本段与最相近身份已分配轨道的重叠，占本段时长的比例。
 *
 * 并入带本来是为"同一个人被分割模型拆进多个槽位"兜底，而那种拆分的两条轨道是**同时**活跃的；
 * 真的换人是接话，几乎不重叠。真机 Sortformer 轨道实测（#77 单人录音 vs 自造走访两人）：
 *
 * | 场景 | 落在带内的轨道 | 时长 | 分数 | 与已分配轨道重叠 |
 * | --- | --- | --- | --- | --- |
 * | #77 同人被拆两槽 | 13.95~19.84 s | 5.89 s | 0.463 | 5.89 s（100%） |
 * | 自造走访 真两人 | 13.81~18.44 s | 4.63 s | 0.468 | 0.74 s（16%） |
 *
 * 分数、时长都分不开这两种情形，重叠占比能分开。不带这个条件时，真实录音里不同人的 CAM++
 * 余弦也会落进 [0.40, 0.50) 并被并进别人名下（客户 #29「第三人并入第一人」、#36「两人并成
 * 一个角色」；自造三段剧本 6 场里 4 场复现）。
 *
 * 14 场真机轨道重放（自造三剧本 MIC/VR 各 3 场 + #77/#35 单人 + #29/#36 + 客户会议 816 +
 * AliMeeting 2/3/4 人）：人数判对 5/14 → 8/14，#77、#35 单人仍为 1 个身份。
 * 与 Android `SpeakerIdentityAssigner.DISTINCT_FLOOR_MIN_OVERLAP_RATIO` 同值。
 */
export const IDENTITY_DISTINCT_FLOOR_MIN_OVERLAP_RATIO: number = 0.5;
/**
 * 短于这个时长的段免除重叠要求，仍走并入带：这么短的段嵌入本就不可靠，让它独自开一个角色
 * 的代价高于并错。
 *
 * 取 1.0 而不是更大：最短发言时长扫描（自造三人轮流各说 D 秒 × 3 轮）实测，放到 2.0 时
 * 1.5 s 与 1.8 s 两档会把第三个人并进第一个人（第三人首句对第一人打 0.41，落在带内又短于
 * 豁免时长），1.2 s 与 2.0 s 两侧却是对的——曲线非单调，属于把豁免开得过大。回到 1.0 后
 * 0.6 s 以上各档全部正确。
 *
 * 与 Android `SpeakerIdentityAssigner.DISTINCT_FLOOR_SHORT_SECONDS` 同值。
 */
export const IDENTITY_DISTINCT_FLOOR_SHORT_SECONDS: number = 1.0;
/**
 * 同槽位续接允许的最大间隔（秒）。
 *
 * Sortformer 的轨道按 9.92 s 块切开，一个人连续说话会被切成**同槽位、首尾相接、互不重叠**的
 * 相邻段——那也是"同一个人被拆成多段"，但重叠为 0，光靠重叠条件会给它开新身份
 * （客户 #36 会议录音实测：19.84~29.76 s 这一段对前一段打 0.407，重叠 0，会多开一个角色）。
 * 所以再加一条：本段与某个身份已分配的**同一槽位**段首尾相接（间隔不超过这个值）时，
 * 只要对那个身份的余弦不低于 [IDENTITY_DISTINCT_FLOOR]，就并入它。
 *
 * 取 0.2 s：块边界切出来的相邻段间隔为 0，真换人时同一槽位上的停顿通常远大于它。
 * 与 Android `SpeakerIdentityAssigner.SLOT_CONTINUATION_GAP_SECONDS` 同值。
 */
export const IDENTITY_SLOT_CONTINUATION_GAP_SECONDS: number = 0.2;
/** 每个身份最多记这么多条已分配时间段，用于算重叠；轨道是块内局部的，远处的段不影响判断。 */
const IDENTITY_RANGE_HISTORY: number = 16;
/**
 * 短于这个时长的发言段不赋身份、也不更新质心。
 *
 * 实测 1.0 s 门槛要牺牲 13% 的发言段换**零**准确率收益，故取 0.5 s（损 2%）。
 * 评测数据的参考段最短 1.27 s，测不出门槛本来要防的短段危害，所以保留一个低门槛而非去掉。
 */
export const IDENTITY_MIN_ASSIGN_SECONDS: number = 0.5;
/** 未赋身份。与公开 `speakerIndex` 的"不确定"取值一致。 */
export const IDENTITY_UNASSIGNED: number = -1;

export class SpeakerIdentityDecision {
  /** 身份编号，或 [IDENTITY_UNASSIGNED]。 */
  identity: number;
  /** 并入已有身份时为余弦相似度；新开身份时为 0（没有可比先验）。 */
  confidence: number;

  constructor(identity: number, confidence: number) {
    this.identity = identity;
    this.confidence = confidence;
  }
}

function dot(a: Float32Array, b: Float32Array): number {
  let sum = 0;
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) sum += a[i] * b[i];
  return sum;
}

function normalized(v: Float32Array): Float32Array {
  let sum = 0;
  for (let i = 0; i < v.length; i++) sum += v[i] * v[i];
  const norm = Math.sqrt(sum);
  if (norm <= 0) return v.slice();
  const out = new Float32Array(v.length);
  for (let i = 0; i < v.length; i++) out[i] = v[i] / norm;
  return out;
}

export class SpeakerIdentityAssigner {
  private centroids: Float32Array[] = [];
  private counts: number[] = [];
  private maxSpeakers: number;
  private threshold: number;
  private minAssignSeconds: number;
  private distinctFloor: number;
  private floorMinOverlapRatio: number;
  private floorShortSeconds: number;
  private slotContinuationGapSeconds: number;
  /** 每个身份已分配的段 [起, 止, 槽位]（秒），下标与 centroids 对应。 */
  private ranges: number[][][] = [];

  constructor(maxSpeakers: number, threshold: number = IDENTITY_MERGE_THRESHOLD,
    minAssignSeconds: number = IDENTITY_MIN_ASSIGN_SECONDS,
    distinctFloor: number = IDENTITY_DISTINCT_FLOOR,
    floorMinOverlapRatio: number = IDENTITY_DISTINCT_FLOOR_MIN_OVERLAP_RATIO,
    floorShortSeconds: number = IDENTITY_DISTINCT_FLOOR_SHORT_SECONDS,
    slotContinuationGapSeconds: number = IDENTITY_SLOT_CONTINUATION_GAP_SECONDS) {
    this.maxSpeakers = Math.max(1, Math.round(maxSpeakers));
    this.threshold = threshold;
    this.minAssignSeconds = Math.max(0, minAssignSeconds);
    this.distinctFloor = distinctFloor;
    this.floorMinOverlapRatio = floorMinOverlapRatio;
    this.floorShortSeconds = Math.max(0, floorShortSeconds);
    this.slotContinuationGapSeconds = Math.max(0, slotContinuationGapSeconds);
  }

  /**
   * 持有"与本段同槽位、首尾相接"那一段的身份；没有则返回 -1。
   * 见 [IDENTITY_SLOT_CONTINUATION_GAP_SECONDS]。
   */
  private slotContinuationIdentity(beginSeconds: number, slot: number): number {
    if (!(slot >= 0) || !(beginSeconds >= 0)) return -1;
    for (let i = 0; i < this.ranges.length; i++) {
      const list = this.ranges[i];
      for (let j = 0; j < list.length; j++) {
        if (list[j][2] === slot &&
          Math.abs(beginSeconds - list[j][1]) <= this.slotContinuationGapSeconds) {
          return i;
        }
      }
    }
    return -1;
  }

  /** 本段与某身份已分配时间段的重叠秒数。没有时间信息时返回 0。 */
  private overlapSeconds(identity: number, beginSeconds: number, endSeconds: number): number {
    if (identity < 0 || identity >= this.ranges.length) return 0;
    if (!(endSeconds > beginSeconds)) return 0;
    let total = 0;
    const list = this.ranges[identity];
    for (let i = 0; i < list.length; i++) {
      const overlap = Math.min(endSeconds, list[i][1]) - Math.max(beginSeconds, list[i][0]);
      if (overlap > 0) total += overlap;
    }
    return total;
  }

  /**
   * 处理一个发言段。必须按到达顺序调用：质心是增量更新的，顺序影响结果。
   *
   * @param embedding 该段的声纹嵌入；内部会再归一化一次，调用方不必保证。
   * @param durationSeconds 该段时长，短于 [IDENTITY_MIN_ASSIGN_SECONDS] 则不赋身份。
   * @param beginSeconds 该段起点（秒），用于算与已有身份的时间重叠，见
   *   [IDENTITY_DISTINCT_FLOOR_MIN_OVERLAP_RATIO]。不传时同人并入带只对短段生效。
   * @param endSeconds 该段终点（秒）。
   * @param slot 该段所在的分割模型槽位，用于识别块边界切出来的同人续接段；负数表示未知。
   */
  assign(embedding: Float32Array, durationSeconds: number,
    beginSeconds: number = Number.NaN, endSeconds: number = Number.NaN,
    slot: number = -1, allowSlotContinuation: boolean = true): SpeakerIdentityDecision {
    if (durationSeconds < this.minAssignSeconds || embedding.length === 0) {
      return new SpeakerIdentityDecision(IDENTITY_UNASSIGNED, 0);
    }
    const e = normalized(embedding);
    let best = -1;
    let score = -1;
    for (let i = 0; i < this.centroids.length; i++) {
      const s = dot(this.centroids[i], e);
      if (s > score) {
        score = s;
        best = i;
      }
    }

    // 同槽位续接优先：块边界把同一个人切成相邻段时，并回持有前一段的那个身份（满员后同样生效，
    // 避免三人声纹模式在 9.92 s 块边界同槽位跳号；若另一人以明显优势 >= 0.15 胜出则不强并）。
    // 经声学停顿切分出的后半段关闭该续接，交由声纹相似度独立判定是否换人。
    const continuation = (best >= 0 && allowSlotContinuation) ?
      this.slotContinuationIdentity(beginSeconds, slot) : -1;
    const continuationScore = continuation >= 0 ? dot(this.centroids[continuation], e) : -1;

    let k: number;
    let confidence: number;
    if (continuation >= 0 && continuationScore >= this.distinctFloor &&
      (best < 0 || score - continuationScore < 0.15)) {
      k = continuation;
      confidence = continuationScore;
    } else if (best >= 0 && score >= this.threshold) {
      k = best;
      confidence = score;
    } else if (best >= 0 && score >= this.distinctFloor &&
      this.centroids.length < this.maxSpeakers &&
      (durationSeconds <= this.floorShortSeconds ||
        this.overlapSeconds(best, beginSeconds, endSeconds) >=
          this.floorMinOverlapRatio * durationSeconds)) {
      // 同一个人被拆成多轨时，两条轨道同时活跃，其嵌入又常落在 [distinctFloor, threshold)
      // 这条带里；真换人是接话、几乎不重叠，必须自己过 threshold 才算同一人。
      // 见 IDENTITY_DISTINCT_FLOOR_MIN_OVERLAP_RATIO。
      k = best;
      confidence = score;
    } else if (this.centroids.length < this.maxSpeakers) {
      this.centroids.push(e.slice());
      this.counts.push(0);
      this.ranges.push([]);
      k = this.centroids.length - 1;
      confidence = 0;                     // 新开身份没有可比的先验
    } else {
      k = best;                           // 满员且都不够像，只能并入最近的
      confidence = Math.max(0, score);
    }

    // 质心 = 历史均值与本段的归一化合成；count 从 0 起，所以首次更新后质心就是该段嵌入
    const centroid = this.centroids[k];
    const merged = new Float32Array(centroid.length);
    for (let i = 0; i < centroid.length; i++) {
      merged[i] = centroid[i] * this.counts[k] + (i < e.length ? e[i] : 0);
    }
    this.counts[k] += 1;
    this.centroids[k] = normalized(merged);
    if (endSeconds > beginSeconds) {
      const list = this.ranges[k];
      list.push([beginSeconds, endSeconds, slot]);
      if (list.length > IDENTITY_RANGE_HISTORY) list.shift();
    }
    return new SpeakerIdentityDecision(k, confidence);
  }

  /** 已开出的身份数。 */
  identityCount(): number {
    return this.centroids.length;
  }

  /**
   * 清空。**不要**按 120 s 公共提交周期调用：质心必须在整个会话内保留，否则身份每个周期
   * 重新编号，那本身就是"角色错乱"的一种形态。只在会话结束时清。
   */
  reset(): void {
    this.centroids = [];
    this.counts = [];
    this.ranges = [];
  }
}
