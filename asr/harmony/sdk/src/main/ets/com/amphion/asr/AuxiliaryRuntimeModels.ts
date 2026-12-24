import { RuntimeReleaseGate, RuntimeSessionLease } from './RuntimeReleaseGate';

/** Internal lifecycle of a resident acoustic backend outside the sherpa pools. */
export interface AuxiliaryRuntimeModel {
  isLoaded(): boolean;
  unload(): Promise<void>;
  activeStreamCount?(): number;
}

export class AuxiliaryRuntimeModels {
  private models: AuxiliaryRuntimeModel[] = [];
  private gate: RuntimeReleaseGate;
  private pending?: Promise<void>;
  private lease?: RuntimeSessionLease;

  constructor(gate: RuntimeReleaseGate) { this.gate = gate; }

  register(model: AuxiliaryRuntimeModel): void {
    if (this.models.indexOf(model) < 0) this.models.push(model);
  }

  isLoaded(): boolean {
    return this.models.some((model: AuxiliaryRuntimeModel): boolean => model.isLoaded());
  }

  activeStreamCount(): number {
    return this.models.reduce((count: number, model: AuxiliaryRuntimeModel): number =>
      count + (model.activeStreamCount?.() ?? 0), 0);
  }

  beginUnload(): void {
    if (this.models.length === 0 || this.pending !== undefined) return;
    if (this.lease === undefined) this.lease = this.gate.retainSession();
    if (this.lease === undefined) return;
    void this.unload().catch((): void => {});
  }

  private unload(): Promise<void> {
    if (this.pending !== undefined) return this.pending;
    const lease = this.lease;
    if (lease === undefined) return Promise.resolve();
    const tasks = this.models.map((model: AuxiliaryRuntimeModel): Promise<void> =>
      Promise.resolve().then((): Promise<void> => model.unload()));
    const task = Promise.all(tasks).then((): void => {});
    this.pending = task;
    task.then((): void => {
      this.pending = undefined;
      this.lease = undefined;
      lease.release();
    }, (error: Object): void => {
      this.pending = undefined;
      // Keep ownership on failure and let Runtime release report that failure.
      lease.recordCloseFailure((): Promise<void> => this.unload(),
        new Error(`Acoustic model unload failed: ${error}`));
    });
    return task;
  }
}
