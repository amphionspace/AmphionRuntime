import { AsrSession, V95StreamingSession } from 'amphion_asr';
import { RecognitionSessionBackend } from './SwitchableRecognitionSession';

/** ArkTS requires explicit interface implementation across HAR boundaries. */
export class CoreRecognitionSessionBackend implements RecognitionSessionBackend {
  private delegate: AsrSession | V95StreamingSession;

  constructor(delegate: AsrSession | V95StreamingSession) { this.delegate = delegate; }

  acceptPcmBytesAsync(audio: ArrayBuffer): Promise<void> {
    return this.delegate.acceptPcmBytesAsync(audio);
  }

  acceptPcmFloatAsync(samples: Float32Array): Promise<void> {
    return this.delegate.acceptPcmFloatAsync(samples);
  }

  requestStopFromCallback(): void { this.delegate.requestStopFromCallback(); }
  stopAsync(): Promise<void> { return this.delegate.stopAsync(); }
  close(): void { this.delegate.close(); }

  start(): void {
    if (this.delegate instanceof V95StreamingSession) this.delegate.start();
  }

  async closeAsync(): Promise<void> {
    this.delegate.close();
    if (this.delegate instanceof V95StreamingSession) await this.delegate.closeAsync();
  }
}
