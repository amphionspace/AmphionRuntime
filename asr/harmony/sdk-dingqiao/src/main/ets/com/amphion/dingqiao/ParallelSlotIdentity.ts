/** Per-session rolling solo-PCM evidence. Slot indices are anonymous tracks,
 * never fixed target identities; every update re-scores real recent evidence. */
export class ParallelSlotIdentity {
  private readonly limit: number;
  private readonly score: (wave: Float32Array) => Promise<number | undefined>;
  private waves: Float32Array[] = [new Float32Array(0), new Float32Array(0), new Float32Array(0), new Float32Array(0)];
  constructor(score: (wave: Float32Array) => Promise<number | undefined>, limit: number = 51200) {
    this.score = score; this.limit = limit;
  }
  async update(slot: number, wave: Float32Array): Promise<number | undefined> {
    if (slot < 0 || slot > 3 || wave.length === 0) return undefined;
    const previous = this.waves[slot];
    const keep = Math.min(previous.length, Math.max(0, this.limit - wave.length));
    const append = Math.min(wave.length, this.limit);
    const joined = new Float32Array(keep + append);
    joined.set(previous.subarray(previous.length - keep), 0);
    joined.set(wave.subarray(wave.length - append), keep);
    this.waves[slot] = joined;
    // No duration gate, no copied previous score, no fabricated silence.
    return await this.score(joined);
  }
  clear(): void {
    this.waves = [new Float32Array(0), new Float32Array(0), new Float32Array(0), new Float32Array(0)];
  }
}
