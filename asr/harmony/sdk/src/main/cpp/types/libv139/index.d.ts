export interface StageTimes { [name: string]: number; }
export interface ProfileResult {
 cacheHit?: number; enrollmentCache?: ArrayBuffer;
 status: string; error: string; text: string; tokens: number[]; operation: number;
 loadMs: number; prepareMs: number; frontendMs: number; encoderMs: number; beamMs: number; totalMs: number;
 rssBeforeKiB: number; rssAfterKiB: number; anonAfterKiB: number; sampledPeakRssKiB: number; processHighWaterKiB: number;
 mixtureSamples: number; registrationSamples: number; stages: StageTimes;
 isFinal?: boolean; isLast?: boolean;
 /** Token emission seconds on the original input timeline, not word alignment. */
 timestamps: number[]; tokenTexts: string[];
 /** Same tokenizer behavior as sherpa: unknown-token rows are retained, counted explicitly. */
 hotwordCount: number; hotwordUnknownRows: number;
 previewText?: string; pendingText: string; pendingTokenStart: number;
 streamId: number; acceptedSamples: number; processedFrames: number; bufferedSamples: number; bufferedFbankFrames: number; bufferedCueFrames: number; bufferedEncoderChunks: number;
 speechObservedThroughSample: number;
 activity: ActivityFrame[]; endpoints: Endpoint[];
}
export interface ActivityFrame { time: number; target: number; other: number; overlap: number; identitySimilarity?: number; }
export interface Endpoint {
 startSample: number; endSample: number; speechEndSample: number;
 tokenStart: number; tokenEnd: number; ownerStatus?: string; reason: string;
 text: string; tokens: number[]; tokenTexts: string[]; timestamps: number[];
}
export interface ScoreBoundary { startSample: number; endSample: number; speechEndSample: number; }
export interface MemoryResult { rssKiB: number; anonKiB: number; hwmKiB: number; sampledPeakRssKiB?: number; }
declare const profile: {
 openDiarization(directory:string,registration:Float32Array,threads?:number):Promise<DiarizationReply>;
 feedDiarization(id:number,pcm:Float32Array,final:boolean):Promise<DiarizationReply>;
 closeDiarization(id:number):Promise<DiarizationReply>;
 pollPartials(streamId:number): PartialSnapshot[];
 /** Immutable acoustic endpoints, available during async accept; no public final side effects. */
 pollScoreBoundaries(streamId: number): ScoreBoundary[];
 load(directory: string, threads: number): Promise<ProfileResult>;
 /** Multiple live streams share resident models and keep independent caches.
  * Native operations remain serialized; concurrent in-flight calls throw BUSY.
  * Close each stream explicitly after finalization or cancellation.
  * endpointSilenceMs defaults to 800; 0 disables silence endpoints; otherwise 500..10000 ms.
  * maxUtteranceSamples defaults to 320000 (20 s); boundaries use 10 ms evidence frames.
  * hotwords preserves sherpa line syntax, including per-line ":3.0" scores.
  * Global hotwordsScore defaults to 1.0, range 0..5. Empty arrays bypass biasing.
  * Nonempty arrays require matching tokens.txt and bbpe.vocab (default model directory).
  * Missing resources / failed encoding fail open explicitly. */
 open(registration: Float32Array, endpointSilenceMs?: number, maxUtteranceSamples?: number, hotwords?: string[], hotwordsScore?: number, bpeVocabPath?: string, earlyScoreBoundaries?: boolean, earlyPartials?: boolean, targetEndpoints?: boolean, enrollmentCache?: ArrayBuffer, sharedPreview?: boolean): Promise<ProfileResult>;
 openStream(registration: Float32Array, endpointSilenceMs?: number, maxUtteranceSamples?: number, hotwords?: string[], hotwordsScore?: number, bpeVocabPath?: string, earlyScoreBoundaries?: boolean, earlyPartials?: boolean, targetEndpoints?: boolean, enrollmentCache?: ArrayBuffer, sharedPreview?: boolean): Promise<ProfileResult>;
 /** At most 160000 samples/write. Empty PCM is allowed for final flush.
  * text/tokens are cumulative; endpoints contain only newly frozen utterances.
  * A nonfinal endpoint does not close or reset acoustic model caches.
  * A model/decoder failure after accept poisons only that stream ID until closeStream.
  * Unknown IDs do not affect other streams; never retry failed PCM.
  */
 accept(streamId: number, pcm: Float32Array, isFinal: boolean): Promise<ProfileResult>;
 closeStream(streamId: number): Promise<ProfileResult>;
 recognize(registration: Float32Array, mixture: Float32Array): Promise<ProfileResult>;
 /** Refuses unload while any stream (including finalized/failed streams) remains open. */
 unload(): Promise<ProfileResult>;
 memory(): MemoryResult;
 startMemoryMonitor(): MemoryResult;
 stopMemoryMonitor(): MemoryResult;
};
export default profile;

export interface PartialSnapshot { pendingTokenStart:number; stableTokenCount:number; acceptedSamples:number; pendingText:string; tokenTexts:string[]; timestamps:number[]; }


export interface SlotFrame {time:number;probabilities:number[];}
export interface DiarizationReply {status:string;error:string;streamId:number;slotFrames:SlotFrame[];diarSamples:number;}
