const FNV_OFFSET_1: number = 0x811c9dc5;
const FNV_PRIME_1: number = 0x01000193;
const FNV_OFFSET_2: number = 0x9e3779b9;
const FNV_PRIME_2: number = 0x85ebca6b;

const SCRATCH_F32: Float32Array = new Float32Array(1);
const SCRATCH_U32: Uint32Array = new Uint32Array(SCRATCH_F32.buffer);

/**
 * 双 32 位 FNV-1a 内容校验和（对齐时零分配读 IEEE-754 位型，非 4 字节对齐时退回单样本视图）。
 * 供滑窗声纹记忆区分同长度不同内容的 PCM 窗，避免任何跨句或裁剪后的假命中。
 */
export function speakerWindowChecksum(
  samples: Float32Array,
  start: number = 0,
  length: number = samples.length - start,
): string {
  const safeStart = Math.max(0, start);
  const safeLength = Math.max(0, Math.min(length, samples.length - safeStart));
  let h1 = FNV_OFFSET_1;
  let h2 = FNV_OFFSET_2;
  const end = safeStart + safeLength;
  if ((samples.byteOffset & 3) === 0 && safeLength > 0) {
    const bits = new Uint32Array(samples.buffer, samples.byteOffset + safeStart * 4, safeLength);
    for (let i = 0; i < bits.length; i++) {
      const v = bits[i];
      h1 = Math.imul(h1 ^ v, FNV_PRIME_1) >>> 0;
      h2 = Math.imul(h2 ^ (v + i), FNV_PRIME_2) >>> 0;
    }
  } else {
    for (let i = safeStart; i < end; i++) {
      SCRATCH_F32[0] = samples[i];
      const v = SCRATCH_U32[0];
      h1 = Math.imul(h1 ^ v, FNV_PRIME_1) >>> 0;
      h2 = Math.imul(h2 ^ (v + (i - safeStart)), FNV_PRIME_2) >>> 0;
    }
  }
  return `${safeLength}:${h1.toString(16)}:${h2.toString(16)}`;
}

/**
 * 有界滑窗声纹 embedding 缓存（与 Android `SpeakerVerifier.Memo` 同口径，默认 256 项 LRU）。
 *
 * SpeakerVAD 每 500 ms 跳、句末投机预算、切分边界校验和干净前缀重打分高度重合；
 * 按内容指纹命中复用已有 embedding，可消除长句重算与 20 s+ 单次 ORT Arena 膨胀。
 */
export class SpeakerWindowMemo {
  private readonly capacity: number;
  private readonly cache: Map<string, Float32Array> = new Map<string, Float32Array>();
  private hitsCount: number = 0;
  private missesCount: number = 0;

  constructor(capacity: number = 256) {
    this.capacity = Math.max(1, Math.round(capacity));
  }

  lookup(
    samples: Float32Array,
    start: number = 0,
    length: number = samples.length - start,
  ): Float32Array | undefined {
    const key = speakerWindowChecksum(samples, start, length);
    const existing = this.cache.get(key);
    if (existing === undefined) {
      this.missesCount += 1;
      return undefined;
    }
    this.hitsCount += 1;
    // Refresh insertion order for true LRU eviction.
    this.cache.delete(key);
    this.cache.set(key, existing);
    return existing;
  }

  put(
    samples: Float32Array,
    embedding: Float32Array,
    start: number = 0,
    length: number = samples.length - start,
  ): void {
    const key = speakerWindowChecksum(samples, start, length);
    if (this.cache.has(key)) {
      this.cache.delete(key);
    } else if (this.cache.size >= this.capacity) {
      const oldestKey = this.cache.keys().next().value as string | undefined;
      if (oldestKey !== undefined) this.cache.delete(oldestKey);
    }
    this.cache.set(key, embedding);
  }

  clear(): void {
    this.cache.clear();
  }

  stats(): number[] {
    return [this.hitsCount, this.missesCount];
  }
}
