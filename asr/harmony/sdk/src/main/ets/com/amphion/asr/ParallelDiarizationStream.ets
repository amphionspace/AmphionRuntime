import profile, { DiarizationReply, SlotFrame } from 'libv139.so';
import { runV95NativeOperation } from './V95StreamingSession';

/** Experimental Sortformer-only stream. Never invokes V95 ASR or its FiLM. */
export class ParallelDiarizationStream {
  private id?: number;
  private closed: boolean = false;
  private readonly ready: Promise<void>;
  constructor(directory: string, registration: Float32Array, prepare: () => Promise<void>) {
    const copy = registration.slice();
    this.ready = ParallelDiarizationStream.run(async (): Promise<void> => {
      await prepare();
      if (this.closed) return;
      const reply = await profile.openDiarization(directory, copy, 2);
      this.check(reply); this.id = reply.streamId;
    });
  }
  private static run<T>(action: () => Promise<T>): Promise<T> {
    return runV95NativeOperation(action);
  }
  private check(reply: DiarizationReply): void {
    if (reply.status !== 'OK') throw new Error(reply.error);
  }
  async waitReady(): Promise<void> { await this.ready; }
  async feed(samples: Float32Array, final: boolean): Promise<SlotFrame[]> {
    await this.ready;
    return ParallelDiarizationStream.run(async (): Promise<SlotFrame[]> => {
      if (this.closed || this.id === undefined) return [];
      const reply = await profile.feedDiarization(this.id, samples, final);
      this.check(reply); return reply.slotFrames;
    });
  }
  async close(): Promise<void> {
    this.closed = true;
    await this.ready.catch((): void => {});
    await ParallelDiarizationStream.run(async (): Promise<void> => {
      if (this.id === undefined) return;
      this.check(await profile.closeDiarization(this.id)); this.id = undefined;
    });
  }
}

export interface ParallelSlotFrame { time: number; probabilities: number[]; }
