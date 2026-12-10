/**
 * Keeps a finish that has already been accepted alive when a legacy host calls shutdown before
 * final/onComplete arrives. Non-finishing shutdown remains immediate and repeated calls are
 * idempotent.
 */
export class FinishShutdownGate {
  private release: () => void;
  private requested: boolean = false;
  private released: boolean = false;

  constructor(release: () => void) {
    this.release = release;
  }

  request(finishing: boolean): boolean {
    if (this.requested) return !this.released && finishing;
    this.requested = true;
    if (!finishing) this.releaseOnce();
    return finishing;
  }

  isPending(): boolean {
    return this.requested && !this.released;
  }

  settle(): void {
    if (this.requested) this.releaseOnce();
  }

  /**
   * 立即终止已挂起的推迟释放（例如新引擎已开始 startListening，不能再让旧会话继续占着
   * 共享执行队列或向调用方串发迟到回调）。未曾 request 或已释放时为空操作。
   */
  forceRelease(): void {
    if (this.requested) this.releaseOnce();
  }

  private releaseOnce(): void {
    if (this.released) return;
    this.released = true;
    this.release();
  }
}
